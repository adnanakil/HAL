#!/usr/bin/env node
/**
 * HAL Browser Agent - Playwright-based browser automation
 * Saves current URL to restore between commands
 */

const { chromium } = require('playwright');
const fs = require('fs');
const path = require('path');
const os = require('os');

// Use persistent directory in ~/.hal so cookies/login sessions survive restarts
const HAL_DIR = path.join(os.homedir(), '.hal');
const USER_DATA_DIR = process.env.HAL_USER_DATA_DIR || path.join(HAL_DIR, 'browser-data');
const SCREENSHOT_DIR = process.env.HAL_SCREENSHOT_DIR || path.join(HAL_DIR, 'screenshots');
const STATE_FILE = process.env.HAL_STATE_FILE || path.join(HAL_DIR, 'browser-url.txt');

// Ensure directories exist
[HAL_DIR, USER_DATA_DIR, SCREENSHOT_DIR].forEach(dir => {
    if (!fs.existsSync(dir)) fs.mkdirSync(dir, { recursive: true });
});

// Decode HTML entities in Node.js (no DOM available)
function decodeHTMLEntities(text) {
    return text
        .replace(/&amp;/g, '&')
        .replace(/&lt;/g, '<')
        .replace(/&gt;/g, '>')
        .replace(/&quot;/g, '"')
        .replace(/&#39;/g, "'")
        .replace(/&#x([0-9a-fA-F]+);/g, (_, hex) => String.fromCharCode(parseInt(hex, 16)))
        .replace(/&#(\d+);/g, (_, dec) => String.fromCharCode(parseInt(dec)));
}

// Extract YouTube video ID from URL
function extractVideoId(url) {
    const match = url.match(/[?&]v=([^&]+)/) || url.match(/youtu\.be\/([^?&]+)/);
    return match ? match[1] : null;
}

// Parse transcript from JSON3 format
function parseJson3Transcript(json) {
    if (!json.events) return '';
    return json.events
        .filter(e => e.segs)
        .map(e => {
            const time = Math.floor((e.tStartMs || 0) / 1000);
            const mins = Math.floor(time / 60);
            const secs = time % 60;
            const timestamp = `[${mins}:${secs.toString().padStart(2, '0')}]`;
            const text = e.segs.map(s => s.utf8).join('').trim();
            return text ? `${timestamp} ${text}` : '';
        })
        .filter(Boolean)
        .join('\n');
}

// Parse transcript from XML timedtext format
function parseXmlTranscript(xml) {
    const textMatches = xml.match(/<text[^>]*>([\s\S]*?)<\/text>/g);
    if (!textMatches) return '';
    return textMatches.map(m => {
        // Extract start time
        const startMatch = m.match(/start="([\d.]+)"/);
        const time = startMatch ? Math.floor(parseFloat(startMatch[1])) : 0;
        const mins = Math.floor(time / 60);
        const secs = time % 60;
        const timestamp = `[${mins}:${secs.toString().padStart(2, '0')}]`;
        // Extract text content and decode entities
        const content = m.replace(/<[^>]+>/g, '').trim();
        const decoded = decodeHTMLEntities(content);
        return decoded ? `${timestamp} ${decoded}` : '';
    }).filter(Boolean).join('\n');
}

// Parse transcript from WebVTT format
function parseWebVTT(vtt) {
    const lines = vtt.split('\n');
    const cues = [];
    let i = 0;
    while (i < lines.length) {
        if (lines[i].includes('-->')) {
            const timeMatch = lines[i].match(/(\d{2}):(\d{2}):(\d{2})/);
            if (timeMatch) {
                const mins = parseInt(timeMatch[1]) * 60 + parseInt(timeMatch[2]);
                const secs = parseInt(timeMatch[3]);
                const timestamp = `[${mins}:${secs.toString().padStart(2, '0')}]`;
                const textLines = [];
                i++;
                while (i < lines.length && lines[i].trim() !== '') {
                    textLines.push(lines[i].trim());
                    i++;
                }
                const text = textLines.join(' ');
                if (text) cues.push(`${timestamp} ${text}`);
            }
        }
        i++;
    }
    return cues.join('\n');
}

function saveUrl(url) {
    if (url && url !== 'about:blank') {
        fs.writeFileSync(STATE_FILE, url);
    }
}

function loadUrl() {
    try {
        return fs.readFileSync(STATE_FILE, 'utf8').trim();
    } catch (e) {
        return null;
    }
}

// Try to parse a caption body (JSON3 or XML)
function parseCaptionBody(body) {
    if (!body || body.length < 200) return '';
    try {
        const json = JSON.parse(body);
        return parseJson3Transcript(json);
    } catch(e) {
        return parseXmlTranscript(body);
    }
}

async function main() {
    const args = process.argv.slice(2);
    const command = args[0];

    if (!command) {
        console.log(JSON.stringify({ error: 'No command. Available: navigate, screenshot, click, type, scroll, content, links, forms, close' }));
        process.exit(1);
    }

    let context, page;

    try {
        // Launch browser with persistent context (keeps cookies/storage)
        context = await chromium.launchPersistentContext(USER_DATA_DIR, {
            headless: false,
            viewport: { width: 1280, height: 900 },
            args: [
                '--window-size=1280,900',
                '--window-position=100,100',
                '--disable-blink-features=AutomationControlled',
            ],
            ignoreDefaultArgs: ['--enable-automation'],
        });

        // Stealth: patch automation fingerprints before any page loads
        await context.addInitScript(() => {
            // Hide webdriver flag
            Object.defineProperty(navigator, 'webdriver', { get: () => false });
            // Hide automation-related Chrome properties
            window.chrome = { runtime: {}, loadTimes: () => {}, csi: () => {} };
            // Patch permissions query for notifications
            const origQuery = window.Notification && Notification.permission;
            if (navigator.permissions) {
                const origPermQuery = navigator.permissions.query;
                navigator.permissions.query = (params) =>
                    params.name === 'notifications'
                        ? Promise.resolve({ state: Notification.permission })
                        : origPermQuery.call(navigator.permissions, params);
            }
            // Hide plugin count (headless has 0)
            Object.defineProperty(navigator, 'plugins', {
                get: () => [1, 2, 3, 4, 5],
            });
            // Hide language inconsistency
            Object.defineProperty(navigator, 'languages', {
                get: () => ['en-US', 'en'],
            });
        });

        page = context.pages()[0] || await context.newPage();

        // For YouTube content extraction, intercept caption network requests
        let interceptedCaptions = null;
        if (command === 'content') {
            const lastUrl = loadUrl();
            const isYTContent = lastUrl && (lastUrl.includes('youtube.com/watch') || lastUrl.includes('youtu.be/'));
            if (isYTContent) {
                // Capture ALL timedtext responses (pick the best one)
                page.on('response', async (response) => {
                    try {
                        const url = response.url();
                        if (url.includes('/api/timedtext') && response.status() === 200) {
                            const body = await response.text();
                            // Only keep responses with actual content (>200 chars)
                            // Empty caption responses are short JSON like {"events":[]}
                            if (body && body.length > 200) {
                                // Keep the longest response (some are partial)
                                if (!interceptedCaptions || body.length > interceptedCaptions.body.length) {
                                    interceptedCaptions = { url, body, length: body.length };
                                }
                            }
                        }
                    } catch(e) {}
                });
            }
        }

        // For commands that need page state, restore last URL
        const needsPage = ['screenshot', 'click', 'click-xy', 'type', 'scroll', 'content', 'html', 'evaluate', 'links', 'forms', 'url'];
        if (needsPage.includes(command)) {
            const lastUrl = loadUrl();
            const currentPageUrl = page.url();
            const needsNavigation = currentPageUrl === 'about:blank' ||
                (command === 'content' && lastUrl && lastUrl.includes('youtube.com/watch'));

            if (lastUrl && needsNavigation) {
                const isYT = lastUrl.includes('youtube.com/watch') || lastUrl.includes('youtu.be/');

                // For YouTube content command: if already on this URL, reload instead of navigate
                // This ensures fresh network requests fire (for caption interception)
                if (isYT && command === 'content' && currentPageUrl.includes('youtube.com/watch')) {
                    await page.reload({ waitUntil: 'load', timeout: 30000 });
                } else {
                    await page.goto(lastUrl, { waitUntil: isYT ? 'load' : 'domcontentloaded', timeout: 30000 });
                }

                if (isYT) {
                    // Wait for YouTube SPA to fully render
                    try {
                        await page.waitForSelector('ytd-watch-metadata, #above-the-fold', { timeout: 10000 });
                    } catch(e) {}

                    // Handle YouTube ads
                    for (let adAttempt = 0; adAttempt < 10; adAttempt++) {
                        const hasAd = await page.evaluate(() => {
                            const adOverlay = document.querySelector('.ytp-ad-player-overlay, .ytp-ad-overlay-container, .ad-showing, .ytp-ad-skip-button-container');
                            const adText = document.querySelector('.ytp-ad-text, .ytp-ad-preview-text');
                            return !!(adOverlay || adText);
                        });
                        if (!hasAd) break;
                        try {
                            const skipBtn = page.locator('.ytp-skip-ad-button, .ytp-ad-skip-button, .ytp-ad-skip-button-modern, button.ytp-skip-ad-button');
                            if (await skipBtn.first().isVisible({ timeout: 500 })) {
                                await skipBtn.first().click();
                                await page.waitForTimeout(1000);
                                continue;
                            }
                        } catch(e) {}
                        await page.waitForTimeout(2000);
                    }

                    // Wait after ad for captions to start loading
                    await page.waitForTimeout(2000);
                } else {
                    await page.waitForTimeout(3000);
                }
            }
        }

        let result;

        switch (command) {
            case 'navigate': {
                const url = args[1];
                if (!url) { result = { error: 'URL required' }; break; }
                await page.goto(url, { waitUntil: 'domcontentloaded', timeout: 30000 });
                await page.waitForTimeout(1000);
                saveUrl(page.url());
                result = { success: true, url: page.url(), title: await page.title() };
                break;
            }

            case 'screenshot': {
                const screenshotPath = path.join(SCREENSHOT_DIR, `screenshot-${Date.now()}.png`);
                await page.screenshot({ path: screenshotPath, fullPage: false });
                result = { success: true, path: screenshotPath, url: page.url(), title: await page.title() };
                break;
            }

            case 'click': {
                const selector = args[1];
                if (!selector) { result = { error: 'Selector required' }; break; }
                await page.click(selector, { timeout: 10000 });
                await page.waitForTimeout(1000);
                saveUrl(page.url());
                result = { success: true, clicked: selector, url: page.url() };
                break;
            }

            case 'click-xy': {
                const x = parseInt(args[1]), y = parseInt(args[2]);
                if (isNaN(x) || isNaN(y)) { result = { error: 'X and Y required' }; break; }
                await page.mouse.click(x, y);
                await page.waitForTimeout(1000);
                saveUrl(page.url());
                result = { success: true, clicked: { x, y }, url: page.url() };
                break;
            }

            case 'type': {
                const selector = args[1];
                const text = args.slice(2).join(' ');
                if (!selector || !text) { result = { error: 'Selector and text required' }; break; }
                await page.fill(selector, text);
                result = { success: true, typed: text, into: selector };
                break;
            }

            case 'press': {
                const key = args[1];
                if (!key) { result = { error: 'Key required (Enter, Tab, etc)' }; break; }
                await page.keyboard.press(key);
                await page.waitForTimeout(500);
                saveUrl(page.url());
                result = { success: true, pressed: key };
                break;
            }

            case 'scroll': {
                const direction = args[1] || 'down';
                const amount = 500;
                if (direction === 'up') await page.mouse.wheel(0, -amount);
                else if (direction === 'down') await page.mouse.wheel(0, amount);
                else if (direction === 'left') await page.mouse.wheel(-amount, 0);
                else await page.mouse.wheel(amount, 0);
                await page.waitForTimeout(300);
                result = { success: true, scrolled: direction };
                break;
            }

            case 'content': {
                const currentUrl = page.url();
                const isYouTube = currentUrl.includes('youtube.com/watch') || currentUrl.includes('youtu.be/');

                // YouTube: extract transcript via multiple strategies
                if (isYouTube) {
                    const videoId = extractVideoId(currentUrl);

                    // Get video metadata from the DOM
                    const ytMeta = await page.evaluate(() => {
                        const info = { title: '', channel: '', description: '' };
                        const titleEl = document.querySelector('h1.ytd-watch-metadata yt-formatted-string, h1.title yt-formatted-string');
                        if (titleEl) info.title = titleEl.textContent?.trim() || '';
                        if (!info.title) info.title = document.title?.replace(' - YouTube', '').trim() || '';
                        const channelEl = document.querySelector('#channel-name a, ytd-channel-name a');
                        if (channelEl) info.channel = channelEl.textContent.trim();
                        // Expand description first
                        try { document.querySelector('tp-yt-paper-button#expand, #expand')?.click(); } catch(e) {}
                        const descEl = document.querySelector('#description-inline-expander, ytd-text-inline-expander, #description .content, meta[name="description"]');
                        if (descEl) info.description = (descEl.content || descEl.innerText?.trim() || descEl.textContent?.trim() || '').substring(0, 3000);
                        return info;
                    });

                    let transcript = '';
                    let transcriptMethod = '';

                    // ── Strategy 1: Check network-intercepted captions ──
                    // The response listener was set up before page navigation
                    if (interceptedCaptions && interceptedCaptions.body) {
                        transcript = parseCaptionBody(interceptedCaptions.body);
                        if (transcript) transcriptMethod = 'network_intercept';
                    }

                    // ── Strategy 2: Fetch caption URL from player response ──
                    // Extract the caption track URL from the player and fetch it
                    // within the page context (uses browser cookies/origin)
                    if (!transcript) {
                        const captionData = await page.evaluate(async () => {
                            try {
                                let tracks = null;

                                // Try ytInitialPlayerResponse (embedded in page)
                                if (window.ytInitialPlayerResponse?.captions?.playerCaptionsTracklistRenderer?.captionTracks) {
                                    tracks = window.ytInitialPlayerResponse.captions.playerCaptionsTracklistRenderer.captionTracks;
                                }

                                // Try the player's getPlayerResponse()
                                if (!tracks) {
                                    const player = document.querySelector('#movie_player');
                                    if (player && player.getPlayerResponse) {
                                        const resp = player.getPlayerResponse();
                                        tracks = resp?.captions?.playerCaptionsTracklistRenderer?.captionTracks;
                                    }
                                }

                                if (!tracks || !tracks.length) return null;

                                // Prefer English, then auto-generated, then first available
                                const track = tracks.find(t => t.languageCode === 'en' && t.kind !== 'asr') ||
                                              tracks.find(t => t.languageCode === 'en') ||
                                              tracks.find(t => t.kind === 'asr') ||
                                              tracks[0];
                                if (!track || !track.baseUrl) return null;

                                // Fetch with json3 format for better parsing
                                let url = track.baseUrl;
                                if (!url.includes('fmt=')) url += '&fmt=json3';

                                const resp = await fetch(url);
                                if (!resp.ok) return null;
                                const text = await resp.text();
                                return text && text.length > 200 ? text : null;
                            } catch(e) {
                                return null;
                            }
                        }).catch(() => null);

                        if (captionData) {
                            transcript = parseCaptionBody(captionData);
                            if (transcript) transcriptMethod = 'player_response_fetch';
                        }
                    }

                    // ── Strategy 3: Trigger captions and wait for network response ──
                    if (!transcript) {
                        // Enable captions via player API
                        await page.evaluate(() => {
                            const player = document.querySelector('#movie_player');
                            if (player) {
                                if (player.loadModule) try { player.loadModule('captions'); } catch(e) {}
                                if (player.setOption) {
                                    try { player.setOption('captions', 'track', { languageCode: 'en' }); } catch(e) {}
                                }
                            }
                        });

                        // Click the CC button
                        try {
                            const ccBtn = await page.$('.ytp-subtitles-button');
                            if (ccBtn) {
                                const pressed = await ccBtn.getAttribute('aria-pressed');
                                if (pressed === 'false') {
                                    await ccBtn.click();
                                }
                            }
                        } catch(e) {}

                        // Wait for timedtext response (up to 5 seconds)
                        await page.waitForTimeout(5000);

                        if (interceptedCaptions && interceptedCaptions.body) {
                            transcript = parseCaptionBody(interceptedCaptions.body);
                            if (transcript) transcriptMethod = 'network_intercept_triggered';
                        }
                    }

                    // ── Strategy 4: "Show transcript" UI panel + DOM scrape ──
                    if (!transcript) {
                        try {
                            const moreBtn = page.locator('button[aria-label="More actions"]');
                            if (await moreBtn.first().isVisible({ timeout: 2000 })) {
                                await moreBtn.first().click();
                                await page.waitForTimeout(1000);

                                const transcriptBtn = page.locator('ytd-menu-service-item-renderer:has-text("transcript"), tp-yt-paper-item:has-text("transcript")');
                                if (await transcriptBtn.first().isVisible({ timeout: 2000 })) {
                                    await transcriptBtn.first().click();
                                    await page.waitForTimeout(2000);

                                    // Check network capture after opening panel
                                    if (interceptedCaptions && interceptedCaptions.body && !transcript) {
                                        transcript = parseCaptionBody(interceptedCaptions.body);
                                        if (transcript) transcriptMethod = 'network_after_ui';
                                    }

                                    // Scrape from the transcript panel DOM
                                    if (!transcript) {
                                        const domTranscript = await page.evaluate(() => {
                                            const segments = document.querySelectorAll(
                                                'ytd-transcript-segment-renderer, ' +
                                                '[target-id="engagement-panel-searchable-transcript"] ytd-transcript-segment-renderer'
                                            );
                                            if (segments.length === 0) return '';
                                            return Array.from(segments).map(seg => {
                                                const time = seg.querySelector('.segment-timestamp, [class*="timestamp"]')?.textContent?.trim() || '';
                                                const text = seg.querySelector('.segment-text, [class*="segment-text"], yt-formatted-string.segment-text')?.textContent?.trim() || '';
                                                return text ? `[${time}] ${text}` : '';
                                            }).filter(Boolean).join('\n');
                                        });
                                        if (domTranscript) {
                                            transcript = domTranscript;
                                            transcriptMethod = 'dom_panel';
                                        }
                                    }
                                } else {
                                    // Close the menu if no transcript option
                                    await page.keyboard.press('Escape');
                                }
                            }
                        } catch(e) {}
                    }

                    const output = {
                        success: true,
                        url: currentUrl,
                        title: ytMeta.title || await page.title(),
                        channel: ytMeta.channel,
                        type: 'youtube_video',
                    };
                    if (ytMeta.description) output.description = ytMeta.description;
                    if (transcript) {
                        const truncated = transcript.length > 50000 ? transcript.substring(0, 50000) + '\n...(truncated)' : transcript;
                        output.transcript = truncated;
                        output.transcript_source = transcriptMethod;
                    } else {
                        output.transcript_error = 'No captions/transcript available for this video. The video may not have subtitles enabled.';
                        output.has_captions = false;
                    }
                    result = output;
                    break;
                }

                // TikTok: extract transcript from rehydration data
                const isTikTok = currentUrl.includes('tiktok.com/') && currentUrl.includes('/video/');
                if (isTikTok) {
                    const ttData = await page.evaluate(() => {
                        try {
                            const script = document.querySelector('script#__UNIVERSAL_DATA_FOR_REHYDRATION__');
                            if (!script) return { error: 'no rehydration data' };
                            const data = JSON.parse(script.textContent);
                            const detail = data['__DEFAULT_SCOPE__']?.['webapp.video-detail'];
                            if (!detail) return { error: 'no video detail' };
                            const item = detail.itemInfo?.itemStruct;
                            if (!item) return { error: 'no item data' };

                            return {
                                title: item.desc || '',
                                author: item.author?.nickname || item.author?.uniqueId || '',
                                subtitleInfos: item.video?.subtitleInfos || [],
                                captionInfos: item.video?.claInfo?.captionInfos || [],
                                noCaptionReason: item.video?.claInfo?.noCaptionReason,
                            };
                        } catch(e) {
                            return { error: e.message };
                        }
                    });

                    if (ttData.error) {
                        result = { success: false, error: ttData.error, url: currentUrl };
                        break;
                    }

                    let transcript = '';
                    let transcriptMethod = '';

                    const subs = ttData.subtitleInfos;
                    if (subs.length > 0) {
                        const enTrack = subs.find(s => s.LanguageCodeName?.startsWith('eng'))
                            || subs.find(s => s.Source === 'ASR')
                            || subs[0];

                        if (enTrack && enTrack.Url) {
                            try {
                                const vttText = await page.evaluate(async (url) => {
                                    try {
                                        const res = await fetch(url);
                                        if (!res.ok) return '';
                                        return await res.text();
                                    } catch(e) { return ''; }
                                }, enTrack.Url);

                                if (vttText) {
                                    transcript = parseWebVTT(vttText);
                                    if (transcript) {
                                        transcriptMethod = `${enTrack.LanguageCodeName} (${enTrack.Source || 'uploaded'})`;
                                    }
                                }
                            } catch(e) {}
                        }
                    }

                    const output = {
                        success: true,
                        url: currentUrl,
                        title: ttData.title,
                        author: ttData.author,
                        type: 'tiktok_video',
                    };
                    if (transcript) {
                        const truncated = transcript.length > 50000 ? transcript.substring(0, 50000) + '\n...(truncated)' : transcript;
                        output.transcript = truncated;
                        output.transcript_source = transcriptMethod;
                    } else {
                        output.transcript_error = 'No transcript/captions available for this video';
                    }
                    result = output;
                    break;
                }

                // Non-YouTube, non-TikTok: standard content extraction
                const structuredData = await page.evaluate(() => {
                    const scripts = document.querySelectorAll('script[type="application/ld+json"]');
                    const data = [];
                    scripts.forEach(s => {
                        try { data.push(JSON.parse(s.textContent)); } catch(e) {}
                    });
                    return data;
                });

                const meta = await page.evaluate(() => {
                    const tags = {};
                    document.querySelectorAll('meta[property], meta[name]').forEach(m => {
                        const key = m.getAttribute('property') || m.getAttribute('name');
                        if (key && (key.startsWith('og:') || key.includes('price') || key.includes('status') || key.includes('description'))) {
                            tags[key] = m.content;
                        }
                    });
                    return tags;
                });

                const content = await page.evaluate(() => {
                    const mainSelectors = ['main', 'article', '[role="main"]', '#content', '.content', '.listing-detail', '.hdp-content'];
                    let root = null;
                    for (const sel of mainSelectors) {
                        root = document.querySelector(sel);
                        if (root) break;
                    }
                    if (!root) root = document.body;

                    const lines = [];
                    const walk = (node) => {
                        if (node.nodeType === 3) {
                            const text = node.textContent.trim();
                            if (text) lines.push(text);
                            return;
                        }
                        if (node.nodeType !== 1) return;
                        const tag = node.tagName.toLowerCase();
                        if (['script', 'style', 'nav', 'footer', 'noscript', 'svg'].includes(tag)) return;
                        const style = window.getComputedStyle(node);
                        if (style.display === 'none' || style.visibility === 'hidden') return;

                        if (['h1','h2','h3','h4'].includes(tag)) {
                            lines.push('\n## ' + node.textContent.trim());
                        } else if (tag === 'a' && node.href && !node.href.startsWith('javascript:')) {
                            const linkText = node.textContent.trim();
                            const href = node.href;
                            if (linkText && href) {
                                lines.push('[' + linkText.substring(0, 120) + '](' + href + ')');
                            }
                        } else if (tag === 'li') {
                            lines.push('• ' + node.textContent.trim());
                        } else {
                            for (const child of node.childNodes) walk(child);
                        }
                    };
                    walk(root);

                    const deduped = lines.filter((line, i) => i === 0 || line !== lines[i-1]);
                    return deduped.join('\n');
                });

                const truncated = content.length > 25000 ? content.substring(0, 25000) + '\n...(truncated)' : content;

                const output = { success: true, url: page.url(), title: await page.title() };
                if (structuredData.length > 0) output.structuredData = structuredData;
                if (Object.keys(meta).length > 0) output.meta = meta;
                output.content = truncated;
                result = output;
                break;
            }

            case 'html': {
                const html = await page.content();
                const truncated = html.length > 30000 ? html.substring(0, 30000) + '\n...(truncated)' : html;
                result = { success: true, html: truncated };
                break;
            }

            case 'evaluate': {
                const js = args.slice(1).join(' ');
                if (!js) { result = { error: 'JavaScript required' }; break; }
                const evalResult = await page.evaluate(js);
                result = { success: true, result: evalResult };
                break;
            }

            case 'links': {
                const links = await page.evaluate(() => {
                    return Array.from(document.querySelectorAll('a[href]')).slice(0, 50).map(a => ({
                        text: (a.textContent || '').trim().substring(0, 80),
                        href: a.href
                    })).filter(l => l.text && l.href && !l.href.startsWith('javascript:'));
                });
                result = { success: true, links, count: links.length };
                break;
            }

            case 'forms': {
                const forms = await page.evaluate(() => {
                    return Array.from(document.querySelectorAll('input, textarea, select, button')).slice(0, 30).map(el => ({
                        tag: el.tagName.toLowerCase(),
                        type: el.type || null,
                        name: el.name || null,
                        id: el.id || null,
                        placeholder: el.placeholder || null,
                        text: (el.textContent || '').trim().substring(0, 40) || null
                    }));
                });
                result = { success: true, forms };
                break;
            }

            case 'url': {
                result = { success: true, url: page.url(), title: await page.title() };
                break;
            }

            case 'close': {
                await context.close();
                try { fs.rmSync(USER_DATA_DIR, { recursive: true }); } catch(e) {}
                try { fs.unlinkSync(STATE_FILE); } catch(e) {}
                result = { success: true, message: 'Browser closed' };
                console.log(JSON.stringify(result));
                process.exit(0);
            }

            default:
                result = { error: `Unknown: ${command}. Use: navigate, screenshot, click, type, scroll, content, links, forms, close` };
        }

        console.log(JSON.stringify(result, null, 2));
        await context.close();

    } catch (error) {
        console.log(JSON.stringify({ error: error.message }));
        if (context) await context.close().catch(() => {});
        process.exit(1);
    }
}

main();
