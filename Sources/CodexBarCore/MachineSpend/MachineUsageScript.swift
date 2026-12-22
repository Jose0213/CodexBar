/// The read-only helper another computer runs, sent over SSH as standard input to `node -`, so nothing has to be
/// installed there beyond Node.js. Works on macOS, Linux and Windows.
///
/// Privacy contract: it prints token counts, model names, times and one-way request hashes. It never prints
/// prompts, replies, file paths, project names, session IDs or account details.
/// Keep its rules identical to `MachineUsageLocalReader`; `MachineSpendTests` compares the two.
enum MachineUsageScript {
    static let source = #"""
    'use strict';
    const fs = require('fs'), os = require('os'), path = require('path'), zlib = require('zlib');
    const crypto = require('crypto');
    const since = Number(process.argv[2]) || 0, home = os.homedir(), env = process.env;
    const rows = new Map();
    let skipped = 0;

    const list = (d) => { try { return fs.readdirSync(d, { withFileTypes: true }); } catch { return []; } };
    function walk(dir, test, out, depth) {
      if (depth > 12) return out;
      for (const e of list(dir)) {
        const p = path.join(dir, e.name);
        if (e.isDirectory()) walk(p, test, out, depth + 1);
        else if (e.isFile() && test(e.name)) out.push(p);
      }
      return out;
    }
    const count = (n) => (Number.isSafeInteger(n) && n > 0 ? n : 0);
    function add(tool, key, ts, model, tokens) {
      if (!Number.isFinite(ts) || ts <= 0 || !tokens.some((n) => n > 0)) return;
      const id = crypto.createHash('sha256').update(key).digest('hex').slice(0, 32);
      const old = rows.get(id);
      if (!old) { rows.set(id, [tool, id, ts, model, ...tokens]); return; }
      // Streaming rewrites one reply several times; the largest counts are the finished ones.
      old[2] = Math.min(old[2], ts);
      tokens.forEach((n, i) => { old[4 + i] = Math.max(old[4 + i], n); });
    }

    // Reads in chunks and decodes only lines that mention a marker, so multi-GB histories stay cheap.
    function eachLine(file, markers, onLine) {
      const fd = fs.openSync(file, 'r'), buf = Buffer.allocUnsafe(4 << 20);
      let carry = Buffer.alloc(0);
      const visit = (line) => {
        if (line.length && markers.some((m) => line.indexOf(m) !== -1)) onLine(line.toString('utf8'));
      };
      try {
        for (let n; (n = fs.readSync(fd, buf, 0, buf.length, null)) > 0;) {
          const data = carry.length ? Buffer.concat([carry, buf.subarray(0, n)]) : buf.subarray(0, n);
          let from = 0;
          for (let nl; (nl = data.indexOf(10, from)) !== -1; from = nl + 1) visit(data.subarray(from, nl));
          carry = Buffer.from(data.subarray(from));
        }
        visit(carry);
      } finally { fs.closeSync(fd); }
    }
    const parse = (line) => { try { return JSON.parse(line); } catch { return null; } };

    const usageMarker = [Buffer.from('"usage"')];
    function claude(file) {
      eachLine(file, usageMarker, (line) => {
        const j = parse(line), m = j && j.message, u = m && m.usage;
        if (!u || j.type !== 'assistant' || !m.model || m.model === '<synthetic>') return;
        if (!m.id && !j.uuid) return;
        const c = u.cache_creation || {}, created = count(u.cache_creation_input_tokens);
        const h1 = count(c.ephemeral_1h_input_tokens);
        const m5 = c.ephemeral_5m_input_tokens == null ? Math.max(0, created - h1)
          : count(c.ephemeral_5m_input_tokens);
        add('claude', `claude:${m.id || j.uuid}:${j.requestId || ''}`, Date.parse(j.timestamp), String(m.model),
          [count(u.input_tokens), count(u.cache_read_input_tokens), m5, h1, count(u.output_tokens)]);
      });
    }

    const codexMarkers = ['"token_count"', '"turn_context"', '"session_meta"'].map((s) => Buffer.from(s));
    function codex(file) {
      let session = null, model = null, last = -1;
      const pending = [];
      const emit = (e) => add('codex', e[0], e[1], model || 'unknown', e[2]);
      const onLine = (line) => {
        const j = parse(line), p = (j && j.payload) || {};
        if (!j) return;
        if (j.type === 'session_meta') { session = p.id || session; return; }
        if (j.type === 'turn_context') {
          model = p.model || model;
          // Usage logged before the first model name belongs to that model.
          if (model) pending.splice(0).forEach(emit);
          return;
        }
        const use = p.type === 'token_count' && p.info && p.info.last_token_usage;
        const total = use && p.info.total_token_usage && count(p.info.total_token_usage.total_tokens);
        if (!total || !session || total === last) return;
        last = total;
        const cached = Math.min(count(use.cached_input_tokens), count(use.input_tokens));
        const event = [`codex:${session}:${total}`, Date.parse(j.timestamp),
          [count(use.input_tokens) - cached, cached, 0, 0, count(use.output_tokens)]];
        if (model) emit(event); else pending.push(event);
      };
      if (file.endsWith('.zst')) {
        if (!zlib.zstdDecompressSync) { skipped++; return; }
        zlib.zstdDecompressSync(fs.readFileSync(file)).toString('utf8').split('\n').forEach((l) => l && onLine(l));
      } else eachLine(file, codexMarkers, onLine);
      pending.forEach(emit);
    }

    function claudeRoots() {
      const roots = [path.join(env.CLAUDE_CONFIG_DIR || path.join(home, '.claude'), 'projects')];
      if (!env.CLAUDE_CONFIG_DIR) roots.push(path.join(home, '.config', 'claude', 'projects'));
      const bases = [path.join(home, 'Library', 'Application Support'), env.APPDATA, path.join(home, '.config')];
      if (env.LOCALAPPDATA) {
        const packages = path.join(env.LOCALAPPDATA, 'Packages');
        for (const e of list(packages)) {
          if (/^claude/i.test(e.name)) bases.push(path.join(packages, e.name, 'LocalCache', 'Roaming'));
        }
      }
      // The desktop app keeps some sessions' transcripts inside its own folder, per account and organization.
      for (const base of bases.filter(Boolean)) {
        for (const app of list(base).filter((e) => e.isDirectory() && /^claude/i.test(e.name))) {
          let level = [path.join(base, app.name, 'local-agent-mode-sessions')];
          for (let i = 0; i < 3; i++) level = level.flatMap((d) => list(d).map((e) => path.join(d, e.name)));
          roots.push(...level.map((d) => path.join(d, '.claude', 'projects')));
        }
      }
      return roots;
    }

    function scan(roots, test, read) {
      const files = new Set(roots.flatMap((r) => walk(r, test, [], 0)));
      for (const f of files) {
        try { if (fs.statSync(f).mtimeMs >= since) read(f); } catch { skipped++; }
      }
    }
    const started = Date.now();
    scan(claudeRoots(), (n) => n.endsWith('.jsonl'), claude);
    const codexHome = env.CODEX_HOME || path.join(home, '.codex');
    scan(['sessions', 'archived_sessions'].map((d) => path.join(codexHome, d)),
      (n) => /^rollout-.*\.jsonl(\.zst)?$/.test(n), codex);

    let out = JSON.stringify({ v: 1, now: started }) + '\n';
    const flush = () => { let b = Buffer.from(out); while (b.length) b = b.subarray(write(b)); out = ''; };
    const write = (b) => {
      try { return fs.writeSync(1, b); } catch (e) { if (e.code === 'EAGAIN') return 0; throw e; }
    };
    for (const r of rows.values()) { out += JSON.stringify(r) + '\n'; if (out.length > 1 << 18) flush(); }
    out += JSON.stringify({ end: rows.size, skipped }) + '\n';
    flush();
    """#
}
