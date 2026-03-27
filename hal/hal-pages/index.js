const express = require('express');
const Redis = require('ioredis');
const crypto = require('crypto');
const { Resvg } = require('@resvg/resvg-js');
const fs = require('fs');
const path = require('path');

const app = express();
app.use(express.json({ limit: '1mb' }));

const redis = new Redis(process.env.REDIS_URL);
const SECRET = process.env.HAL_SECRET;
const PORT = process.env.PORT || 3000;

// Load fonts for OG image generation
const interRegular = fs.readFileSync(path.join(__dirname, 'fonts', 'Inter-Regular.ttf'));
const interBold = fs.readFileSync(path.join(__dirname, 'fonts', 'Inter-Bold.ttf'));
let satori;
const satoriReady = import('satori').then(m => { satori = m.default; }).catch(e => console.error('Failed to load satori:', e));

function generateId() {
  return crypto.randomBytes(6).toString('base64url');
}

function generateToken() {
  return crypto.randomBytes(16).toString('base64url');
}

function checkSecret(req, res) {
  if (req.body.secret !== SECRET) {
    res.status(401).json({ error: 'Unauthorized' });
    return false;
  }
  return true;
}

function stripHtml(html) {
  return html.replace(/<[^>]*>/g, ' ').replace(/\s+/g, ' ').trim();
}

function escapeHtml(str) {
  return String(str)
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;');
}

function renderPage(page, url, editable) {
  const description = stripHtml(page.content).slice(0, 200);
  return `<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>${escapeHtml(page.title)}</title>
<meta name="description" content="${escapeHtml(description)}">
<meta property="og:title" content="${escapeHtml(page.title)}">
<meta property="og:description" content="${escapeHtml(description)}">
<meta property="og:type" content="article">
<meta property="og:url" content="${url}">
<meta property="og:image" content="${url}/card.png">
<meta property="og:image:width" content="1200">
<meta property="og:image:height" content="630">
<meta property="og:site_name" content="HAL Notes">
<style>
  * { margin: 0; padding: 0; box-sizing: border-box; }
  body {
    font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', Georgia, serif;
    line-height: 1.7;
    color: #1a1a1a;
    background: #fff;
    padding: 2rem 1.25rem;
    max-width: 680px;
    margin: 0 auto;
  }
  h1, .page-title {
    font-size: 1.75rem;
    font-weight: 700;
    margin-bottom: 0.25rem;
    line-height: 1.3;
  }
  .page-title { border: none; outline: none; width: 100%; }
  .page-title:focus { background: #fafafa; border-radius: 4px; }
  .meta {
    color: #999;
    font-size: 0.85rem;
    margin-bottom: 1.5rem;
    padding-bottom: 1.5rem;
    border-bottom: 1px solid #eee;
  }
  .content { min-height: 100px; }
  .content:focus { outline: none; background: #fafafa; border-radius: 4px; padding: 0.5rem; margin: -0.5rem; }
  .content h2 { font-size: 1.3rem; margin: 1.5rem 0 0.5rem; }
  .content h3 { font-size: 1.1rem; margin: 1.25rem 0 0.4rem; }
  .content p { margin-bottom: 1rem; }
  .content ul, .content ol { margin: 0.5rem 0 1rem 1.5rem; }
  .content li { margin-bottom: 0.35rem; }
  .content a { color: #2563eb; text-decoration: none; }
  .content a:hover { text-decoration: underline; }
  .content strong { font-weight: 600; }
  .content table {
    width: 100%;
    border-collapse: collapse;
    margin: 1rem 0;
    font-size: 0.95rem;
  }
  .content th, .content td {
    text-align: left;
    padding: 0.6rem 0.75rem;
    border-bottom: 1px solid #eee;
  }
  .content th {
    font-weight: 600;
    border-bottom: 2px solid #ddd;
  }
  .content img { max-width: 100%; height: auto; border-radius: 8px; margin: 1rem 0; }
  .content blockquote {
    border-left: 3px solid #ddd;
    padding-left: 1rem;
    color: #555;
    margin: 1rem 0;
  }
  .content code {
    background: #f5f5f5;
    padding: 0.15rem 0.35rem;
    border-radius: 3px;
    font-size: 0.9em;
  }
  .footer {
    margin-top: 3rem;
    padding-top: 1rem;
    border-top: 1px solid #eee;
    color: #bbb;
    font-size: 0.8rem;
    text-align: center;
  }
  .share-bar {
    display: flex;
    gap: 0.5rem;
    justify-content: center;
    margin-top: 2rem;
  }
  .share-bar button {
    display: inline-flex;
    align-items: center;
    gap: 0.4rem;
    background: #f5f5f5;
    border: 1px solid #e0e0e0;
    border-radius: 8px;
    padding: 0.5rem 1rem;
    font-size: 0.9rem;
    color: #333;
    cursor: pointer;
    font-family: inherit;
    -webkit-tap-highlight-color: transparent;
  }
  .share-bar button:active { background: #eee; }
  .toolbar {
    position: sticky;
    top: 0;
    background: #fff;
    border-bottom: 1px solid #eee;
    padding: 0.5rem 0;
    margin: -2rem -1.25rem 1.5rem;
    padding: 0.6rem 1.25rem;
    display: flex;
    gap: 0.25rem;
    align-items: center;
    z-index: 10;
    flex-wrap: wrap;
  }
  .toolbar button {
    background: none;
    border: 1px solid #ddd;
    border-radius: 4px;
    padding: 0.3rem 0.6rem;
    cursor: pointer;
    font-size: 0.85rem;
    color: #333;
    font-family: inherit;
  }
  .toolbar button:hover { background: #f5f5f5; }
  .toolbar button:active { background: #eee; }
  .toolbar .sep { width: 1px; height: 1.2rem; background: #ddd; margin: 0 0.25rem; }
  .save-btn {
    background: #2563eb !important;
    color: #fff !important;
    border-color: #2563eb !important;
    font-weight: 600;
    margin-left: auto;
  }
  .save-btn:hover { background: #1d4ed8 !important; }
  .save-btn.saved { background: #16a34a !important; border-color: #16a34a !important; }
  .edit-hint {
    color: #999;
    font-size: 0.8rem;
    margin-bottom: 1rem;
  }
</style>
</head>
<body>
  ${editable ? `<div class="toolbar">
    <button onclick="fmt('bold')" title="Bold"><strong>B</strong></button>
    <button onclick="fmt('italic')" title="Italic"><em>I</em></button>
    <button onclick="fmt('underline')" title="Underline"><u>U</u></button>
    <div class="sep"></div>
    <button onclick="fmt('insertUnorderedList')" title="Bullet list">&#8226; List</button>
    <button onclick="fmt('insertOrderedList')" title="Numbered list">1. List</button>
    <div class="sep"></div>
    <button onclick="fmtBlock('h2')" title="Heading">H2</button>
    <button onclick="fmtBlock('h3')" title="Subheading">H3</button>
    <button onclick="fmtBlock('blockquote')" title="Quote">&ldquo;</button>
    <div class="sep"></div>
    <button onclick="addLink()" title="Link">Link</button>
    <button class="save-btn" id="saveBtn" onclick="save()">Save</button>
  </div>` : ''}
  ${editable
    ? `<input class="page-title" id="pageTitle" value="${escapeHtml(page.title)}" placeholder="Title">`
    : `<h1>${escapeHtml(page.title)}</h1>`}
  <div class="meta">${new Date(page.created_at).toLocaleDateString('en-US', { year: 'numeric', month: 'long', day: 'numeric' })}${editable ? ' &middot; Editing' : ''}</div>
  <div class="content" id="pageContent" ${editable ? 'contenteditable="true"' : ''}>${page.content}</div>
  ${!editable ? `<div class="share-bar">
    <button onclick="shareToNotes()">&#9998; Save to Notes</button>
    <button onclick="copyContent()">&#128203; Copy</button>
  </div>` : ''}
  <div class="footer">Shared via HAL</div>
  ${!editable ? `<script>
    function shareToNotes() {
      if (navigator.share) {
        navigator.share({
          title: ${JSON.stringify(escapeHtml(page.title))},
          text: document.getElementById('pageContent').innerText,
          url: '${url}'
        }).catch(function() {});
      } else {
        copyContent();
      }
    }
    function copyContent() {
      var el = document.getElementById('pageContent');
      var range = document.createRange();
      range.selectNodeContents(el);
      var sel = window.getSelection();
      sel.removeAllRanges();
      sel.addRange(range);
      document.execCommand('copy');
      sel.removeAllRanges();
      var btn = event.target.closest('button');
      var orig = btn.innerHTML;
      btn.innerHTML = '&#10003; Copied';
      setTimeout(function() { btn.innerHTML = orig; }, 2000);
    }
  </script>` : ''}
  ${editable ? `<script>
    var pageId = ${JSON.stringify(page.id)};
    var editToken = new URLSearchParams(location.search).get('edit');
    function fmt(cmd) { document.execCommand(cmd, false, null); }
    function fmtBlock(tag) { document.execCommand('formatBlock', false, '<' + tag + '>'); }
    function addLink() {
      var url = prompt('URL:');
      if (url) document.execCommand('createLink', false, url);
    }
    function save() {
      var btn = document.getElementById('saveBtn');
      btn.textContent = 'Saving...';
      fetch('/api/pages/' + pageId, {
        method: 'PATCH',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          title: document.getElementById('pageTitle').value,
          content: document.getElementById('pageContent').innerHTML,
          edit_token: editToken
        })
      }).then(function(r) { return r.json(); }).then(function(d) {
        if (d.updated) {
          btn.textContent = 'Saved';
          btn.classList.add('saved');
          setTimeout(function() { btn.textContent = 'Save'; btn.classList.remove('saved'); }, 2000);
        } else {
          btn.textContent = 'Error';
          setTimeout(function() { btn.textContent = 'Save'; }, 2000);
        }
      }).catch(function() {
        btn.textContent = 'Error';
        setTimeout(function() { btn.textContent = 'Save'; }, 2000);
      });
    }
  </script>` : ''}
</body>
</html>`;
}

// --- API Routes ---

// Create a page
app.post('/api/pages', async (req, res) => {
  if (!checkSecret(req, res)) return;

  const { title, content, author_phone, allowed_phones } = req.body;
  if (!title || !content) {
    return res.status(400).json({ error: 'title and content are required' });
  }

  const id = generateId();
  const edit_token = generateToken();
  const page = {
    id,
    title,
    content,
    author_phone: author_phone || '',
    allowed_phones: allowed_phones || [],
    edit_token,
    created_at: new Date().toISOString(),
    updated_at: new Date().toISOString(),
  };

  await redis.set(`page:${id}`, JSON.stringify(page));

  if (author_phone) {
    await redis.sadd(`user:${author_phone}:pages`, id);
  }

  const baseUrl = `https://${req.get('host')}`;
  res.json({
    id,
    url: `${baseUrl}/p/${id}`,
    edit_url: `${baseUrl}/p/${id}?edit=${edit_token}`,
  });
});

// OG image card using satori + resvg
app.get('/p/:id/card.png', async (req, res) => {
  await satoriReady;
  if (!satori) return res.status(503).json({ error: 'satori not loaded' });

  const data = await redis.get(`page:${req.params.id}`);
  if (!data) return res.status(404).end();

  const page = JSON.parse(data);
  const title = page.title || 'Untitled';
  const desc = stripHtml(page.content).slice(0, 140);

  try {
    const svg = await satori(
      {
        type: 'div',
        props: {
          style: {
            display: 'flex',
            flexDirection: 'column',
            width: '100%',
            height: '100%',
            background: '#fff',
            padding: '60px 80px',
            fontFamily: 'Inter',
          },
          children: [
            {
              type: 'div',
              props: {
                style: {
                  position: 'absolute',
                  left: 0,
                  top: 0,
                  width: '6px',
                  height: '100%',
                  background: '#2563eb',
                },
              },
            },
            {
              type: 'div',
              props: {
                style: {
                  fontSize: '44px',
                  fontWeight: 700,
                  color: '#1a1a1a',
                  lineHeight: 1.3,
                  marginTop: '40px',
                },
                children: title,
              },
            },
            {
              type: 'div',
              props: {
                style: {
                  fontSize: '22px',
                  color: '#777',
                  lineHeight: 1.5,
                  marginTop: '24px',
                },
                children: desc,
              },
            },
            {
              type: 'div',
              props: {
                style: {
                  fontSize: '18px',
                  color: '#bbb',
                  marginTop: 'auto',
                },
                children: 'halnotes.xyz',
              },
            },
          ],
        },
      },
      {
        width: 1200,
        height: 630,
        fonts: [
          { name: 'Inter', data: interRegular, weight: 400, style: 'normal' },
          { name: 'Inter', data: interBold, weight: 700, style: 'normal' },
        ],
      }
    );

    const resvg = new Resvg(svg, { fitTo: { mode: 'width', value: 1200 } });
    const png = resvg.render().asPng();

    res.set('Content-Type', 'image/png');
    res.set('Cache-Control', 'public, max-age=3600');
    res.send(png);
  } catch (e) {
    console.error('OG image error:', e.message, e.stack);
    res.status(500).json({ error: e.message });
  }
});

// View a page (rendered HTML) — with ?edit=TOKEN for edit mode
app.get('/p/:id', async (req, res) => {
  const data = await redis.get(`page:${req.params.id}`);
  if (!data) return res.status(404).send('<h1>Page not found</h1>');

  const page = JSON.parse(data);

  // Access check
  if (page.allowed_phones && page.allowed_phones.length > 0) {
    const phone = req.query.phone;
    if (!phone || !page.allowed_phones.includes(phone)) {
      return res.status(403).send('<h1>Access denied</h1><p>You don\'t have permission to view this page.</p>');
    }
  }

  const editable = req.query.edit && req.query.edit === page.edit_token;
  const pageUrl = `https://${req.get('host')}/p/${page.id}`;
  res.send(renderPage(page, pageUrl, editable));
});

// Get page as JSON (for API consumers)
app.get('/api/pages/:id', async (req, res) => {
  const data = await redis.get(`page:${req.params.id}`);
  if (!data) return res.status(404).json({ error: 'not found' });

  const page = JSON.parse(data);

  if (page.allowed_phones && page.allowed_phones.length > 0) {
    const phone = req.query.phone;
    if (!phone || !page.allowed_phones.includes(phone)) {
      return res.status(403).json({ error: 'access denied' });
    }
  }

  res.json(page);
});

// List pages for a user
app.get('/api/pages', async (req, res) => {
  const phone = req.query.phone;
  const secret = req.query.secret;
  if (secret !== SECRET) return res.status(401).json({ error: 'Unauthorized' });
  if (!phone) return res.status(400).json({ error: 'phone is required' });

  const ids = await redis.smembers(`user:${phone}:pages`);
  const pages = [];
  for (const id of ids) {
    const data = await redis.get(`page:${id}`);
    if (data) {
      const page = JSON.parse(data);
      pages.push({ id: page.id, title: page.title, created_at: page.created_at, updated_at: page.updated_at });
    }
  }
  res.json({ pages });
});

// Update a page — accepts either secret (HAL) or edit_token (browser)
app.patch('/api/pages/:id', async (req, res) => {
  const data = await redis.get(`page:${req.params.id}`);
  if (!data) return res.status(404).json({ error: 'not found' });

  const page = JSON.parse(data);

  // Auth: either HAL secret or per-page edit token
  const hasSecret = req.body.secret === SECRET;
  const hasToken = req.body.edit_token && req.body.edit_token === page.edit_token;
  if (!hasSecret && !hasToken) {
    return res.status(401).json({ error: 'Unauthorized' });
  }

  if (req.body.title) page.title = req.body.title;
  if (req.body.content) page.content = req.body.content;
  if (req.body.allowed_phones !== undefined) page.allowed_phones = req.body.allowed_phones;
  page.updated_at = new Date().toISOString();

  await redis.set(`page:${page.id}`, JSON.stringify(page));
  res.json({ id: page.id, updated: true });
});

// Delete a page
app.delete('/api/pages/:id', async (req, res) => {
  if (!checkSecret(req, res)) return;

  const data = await redis.get(`page:${req.params.id}`);
  if (!data) return res.status(404).json({ error: 'not found' });

  const page = JSON.parse(data);

  await redis.del(`page:${page.id}`);
  if (page.author_phone) {
    await redis.srem(`user:${page.author_phone}:pages`, page.id);
  }
  res.json({ deleted: true });
});

app.listen(PORT, () => {
  console.log(`hal-pages listening on port ${PORT}`);
});
