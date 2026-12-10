// Tako Tab landing page demos.
//
// Every grey suggestion on the page comes from examples.js: Tako Tab's own request, prompt and
// display code, replayed with a local model on synthetic screens (scripts/landing_examples.py).
// For each scenario it holds what the ghost showed after each typed prefix, with and without
// screen text, plus a longer decode of the same request for refills.
//
// The demos replay those answers through the rules the app follows while you type: Tab takes one
// word (never the punctuation ending it), typing the same letters keeps the suggestion, a shown
// word never changes, refills only add words at the end, and the first different letter retires
// the suggestion so the answer for the new prefix takes over.

(function () {
  "use strict";

  const data = window.TAKO_EXAMPLES;
  const LETTER = /[\p{L}\p{N}]/u;
  // How long after the last key Tako Tab shows more than the next word of a suggestion
  // (`SuggestionCoordinator.typingPauseBeforeFollowingWords`).
  const PAUSE_MS = 350;
  const reducedMotion = window.matchMedia("(prefers-reduced-motion: reduce)").matches;

  // Which moments the page shows, named by the text typed so far. `context`: where each scenario's
  // two answers (with and without screen text) are compared. `steer`: a suggestion shown after
  // `before`, and the one that replaces it once the writer has typed `after` instead. `log`: the
  // scenarios whose suggestions fill the completion log.
  const PAGE = {
    context: {
      "landing-openreview": "We added the no-curriculum ",
      "landing-github": "need a looser atol ",
      "landing-messages": "we still have until ",
    },
    steer: [
      { id: "landing-openreview", title: "Rebutting Reviewer 2xQf", before: "and reran GSM8K with ", after: "5 " },
      { id: "landing-slack", title: "Answering in #runs", before: "I'll restart from ", after: "the step 40,000 " },
    ],
    log: ["landing-slack", "landing-github", "landing-messages", "landing-openreview"],
  };

  // ---------------------------------------------------------------------------------------------
  // Suggestion rules

  /** The piece of `ghost` one Tab takes: leading space and the next word, without the punctuation
   *  that ends it; punctuation on its own binds to the word after it. */
  // One Tab unit, as Tako Tab cuts it: a word with the punctuation and spaces that end it.
  function nextUnit(ghost) {
    const m = /^\s*\S+/.exec(ghost);
    if (!m) return "";
    const token = m[0];
    const rest = ghost.slice(token.length);
    if (!LETTER.test(token)) {
      return /\S/.test(rest) ? token + nextUnit(rest) : token;
    }
    return token + /^[^\S\n]*/.exec(rest)[0];
  }

  function wordCount(text) {
    return (text.match(/\S+/g) || []).filter((w) => LETTER.test(w)).length;
  }

  /** A suggestion session: a decoded text (`pool`) of which `start..end` is on screen. */
  function makeSession(answer, longer) {
    const shown = answer[0];
    const pool = longer && longer.startsWith(shown) ? longer : shown;
    return { pool, start: 0, end: shown.length, target: Math.max(wordCount(shown), 1), ms: answer[1] };
  }

  /** Refill keeps about as many words ahead as the first answer showed, adding only at the end. */
  function refill(session) {
    let grew = false;
    while (wordCount(session.pool.slice(session.start, session.end)) < session.target && session.end < session.pool.length) {
      const unit = nextUnit(session.pool.slice(session.end)) || session.pool.slice(session.end);
      session.end += unit.length;
      grew = true;
    }
    return grew;
  }

  /** A writer who presses Tab only when it saves real typing: the word left to write has more than
   *  three letters. Shorter pieces ("e", "the", "up") are quicker to type than to Tab. */
  const tabsLongWords = (unit) => unit.trim().length > 3;

  /**
   * Replays a scenario's reference text through the suggestion rules. When the next shown word is
   * the one the writer meant, `tabs(unit)` decides whether they take it with Tab or type it
   * through; otherwise they type their own letters. Returns one frame per visible change.
   */
  function simulate(id, condition, tabs) {
    const sc = data.scenarios[id];
    const ref = sc.text;
    const answers = sc[condition];
    const longer = condition === "screen" ? sc.long || {} : {};
    const frames = [];
    let i = 0;
    let session = null;
    const ghostText = () => (session ? session.pool.slice(session.start, session.end) : "");
    const push = (action, extra) => frames.push(Object.assign({ action, typed: ref.slice(0, i), ghost: ghostText() }, extra));
    const consumed = () => {
      if (session && session.start >= session.end) session = null;
    };

    while (i < ref.length) {
      if (!session) {
        const answer = answers[i];
        if (answer && /\S/.test(answer[0])) {
          session = makeSession(answer, longer[i]);
          push("show", { ms: answer[1], at: i });
        }
      }
      if (!session) {
        i += 1;
        push("type", { key: ref[i - 1] });
        continue;
      }
      const unit = nextUnit(ghostText());
      if (unit && LETTER.test(unit) && ref.startsWith(unit, i)) {
        if (tabs(unit)) {
          i += unit.length;
          session.start += unit.length;
          push("tab", { text: unit });
        } else {
          for (const ch of unit) {
            i += 1;
            session.start += 1;
            push("through", { key: ch });
          }
        }
        if (refill(session)) push("refill");
        consumed();
        continue;
      }
      const ch = ref[i];
      i += 1;
      if (ghostText()[0] === ch) {
        session.start += 1;
        push("through", { key: ch });
        consumed();
      } else {
        const retired = ghostText();
        session = null;
        push("type", { key: ch, diverged: retired });
      }
    }
    return frames;
  }

  // ---------------------------------------------------------------------------------------------
  // Rendering

  function escapeHTML(text) {
    return text.replace(/[&<>"]/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" }[c]));
  }

  /** Field HTML: typed text, caret, then the ghost with the next Tab's piece underlined, then any
   *  text that was already after the caret (`options.suffix`). */
  function fieldHTML(prefix, typed, ghost, options = {}) {
    let html = escapeHTML(prefix + typed) + '<span class="caret"></span>';
    if (ghost) {
      const unit = nextUnit(ghost);
      const lead = unit.match(/^\s*/)[0];
      const rest = ghost.slice(unit.length);
      const marked = (text) => (options.marks ? markWords(text, options.marks) : escapeHTML(text));
      // Words a refill just added are set apart in the still frames.
      const added = options.added ? Math.max(0, rest.length - options.added) : rest.length;
      html += '<span class="ghost' + (options.fresh ? " fresh" : "") + '">' + escapeHTML(lead) +
        '<span class="next">' + marked(unit.slice(lead.length)) + "</span>" + marked(rest.slice(0, added)) +
        (added < rest.length ? '<span class="' + (options.addedClass || "added") + '">' + marked(rest.slice(added)) + "</span>" : "") + "</span>";
    }
    return html + escapeHTML(options.suffix || "");
  }

  /** Words of `text` that also appear in the window's own text, for highlighting both. */
  function sharedWords(text, screen) {
    const screenWords = new Set((screen.toLowerCase().match(/[\p{L}\p{N}][\p{L}\p{N}.:'-]*[\p{L}\p{N}]|\p{N}/gu) || []));
    const words = (text.match(/[\p{L}\p{N}][\p{L}\p{N}.:'-]*[\p{L}\p{N}]|\p{N}/gu) || []).filter((w) => {
      const lower = w.toLowerCase();
      return screenWords.has(lower) && lower.length >= (/\p{N}/u.test(lower) ? 2 : 4) && !STOPWORDS.has(lower);
    });
    return new Set(words.map((w) => w.toLowerCase()));
  }
  const STOPWORDS = new Set("that this with from have your will been were they them then than what when where which there their about would could should into just also more some only".split(" "));

  function markWords(text, marks) {
    return text.split(/([\p{L}\p{N}][\p{L}\p{N}.:'-]*[\p{L}\p{N}]|\p{N})/u).map((part, index) =>
      index % 2 === 1 && marks.has(part.toLowerCase()) ? "<mark>" + escapeHTML(part) + "</mark>" : escapeHTML(part)).join("");
  }

  /** Highlights `marks` in the window's static text (everything but the field). */
  function markWindow(root, marks) {
    root.querySelectorAll("mark[data-auto]").forEach((m) => m.replaceWith(document.createTextNode(m.textContent)));
    root.normalize();
    if (!marks.size) return;
    const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT, {
      acceptNode: (node) => (node.parentElement.closest("[data-field]") ? NodeFilter.FILTER_REJECT : NodeFilter.FILTER_ACCEPT),
    });
    const nodes = [];
    while (walker.nextNode()) nodes.push(walker.currentNode);
    for (const node of nodes) {
      const html = markWords(node.textContent, marks);
      if (!html.includes("<mark>")) continue;
      const span = document.createElement("span");
      span.innerHTML = html.replaceAll("<mark>", '<mark data-auto="">');
      node.replaceWith(...span.childNodes);
    }
  }

  function screenText(root) {
    const clone = root.cloneNode(true);
    clone.querySelectorAll("[data-field]").forEach((f) => f.remove());
    return clone.textContent;
  }

  /** The end of `text` that fits a small card, cut at a word. */
  function tail(text, max) {
    if (text.length <= max) return text;
    const cut = text.slice(text.length - max);
    return "…" + cut.slice(cut.indexOf(" ") + 1);
  }

  // ---------------------------------------------------------------------------------------------
  // Hero: one reply written live

  /** Plays one scenario in real time in `figure`'s field: the hero, and the fill-in-the-middle demo,
   *  whose field already holds text after the caret. */
  function setupLive(figure) {
    if (!figure) return;
    const id = figure.querySelector("[data-scenario]").dataset.scenario;
    const field = figure.querySelector("[data-field]");
    const hud = figure.querySelector("[data-tab-hud]");
    const sc = data.scenarios[id];
    const frames = liveTyping(id, tabsLongWords, seeded(7));

    // A new suggestion fades in as a whole; streamed and refilled words fade in as they arrive.
    // The composer keeps one height and scrolls, like a real one, so the page never moves.
    const render = (frame, previous) => {
      const grows = previous && previous.ghost && frame.ghost.startsWith(previous.ghost) && frame.typed === previous.typed;
      const fresh = Boolean(frame.ghost) && !(previous && previous.ghost);
      const added = grows ? frame.ghost.length - previous.ghost.length : 0;
      field.innerHTML = fieldHTML(sc.prefix, frame.typed, frame.ghost, { fresh, added, addedClass: "fresh", suffix: sc.suffix });
      const caret = field.querySelector(".caret");
      field.scrollTop = Math.max(0, caret.offsetTop - field.clientHeight + caret.offsetHeight * 2);
    };
    const blank = { typed: "", ghost: "" };
    if (reducedMotion) {
      render(frames.find((f) => f.ghost.length > 20 && f.typed.length > 20) ||
        frames.reduce((best, f) => (f.ghost.length > best.ghost.length ? f : best), frames[frames.length - 1]));
      return;
    }

    // The Tab label, as a screen recorder shows keys: one calm label that stays up while Tabs
    // keep coming within a moment of each other and fades only after the last, instead of
    // blinking with every press.
    const HOLD = 1200;
    const hudHold = frames.map((frame, k) => {
      if (frame.action !== "tab") return 0;
      const next = frames.slice(k + 1).find((f) => f.action === "tab");
      return next && next.at - frame.at < HOLD ? next.at - frame.at + 100 : 550;
    });

    let timer = null;
    let hudTimer = null;
    let index = 0;
    let visible = false;
    const play = () => {
      if (!visible) { timer = null; return; }
      if (index >= frames.length) {
        timer = setTimeout(() => { index = 0; render(blank); play(); }, 2600);
        return;
      }
      const k = index;
      const frame = frames[k];
      timer = setTimeout(() => {
        field.classList.toggle("typing", frame.action === "type" || frame.action === "through");
        if (frame.action === "tab" && hud) {
          hud.classList.add("show");
          clearTimeout(hudTimer);
          hudTimer = setTimeout(() => hud.classList.remove("show"), hudHold[k]);
        }
        render(frame, frames[k - 1] || blank);
        index += 1;
        play();
      }, frame.at - (k ? frames[k - 1].at : 0));
    };
    render(blank);
    new IntersectionObserver((entries) => {
      visible = entries[0].isIntersecting;
      if (visible && !timer) timer = setTimeout(play, 600);
    }).observe(figure);
  }

  /**
   * One reply written in real time, the way the app shows it. After each key the app asks again
   * (a debounce of about 10 ms on this hardware) and the replayed answer for the new text streams
   * in word by word over its measured decode time, the first word at a fifth of it: Tako Tab
   * measured 28 ms to the first word of Gemma 4 E4B's 149 ms decodes (p50, real prompts). A key
   * that matches the ghost types through it and the ghost stays; any other key retires it.
   *
   * While keys keep coming, the ghost shows only its next word ("Only show the next word while
   * typing fast", on by default): the rest appears once the writer pauses for `PAUSE_MS`, as Tako
   * Tab's `typingPauseBeforeFollowingWords`, or takes a word with Tab. A ghost shown whole before
   * the typing began is held to its next word too, and its words come back with the pause.
   *
   * The writer types at a quick human pace and takes a shown word with Tab when `tabs(unit)` says
   * so, 180-220 ms after it is on screen and 150-205 ms after another Tab (reaction times from
   * a real completion log). Returns one frame per visible change, stamped with its time `at`.
   */
  function liveTyping(id, tabs, random) {
    const sc = data.scenarios[id];
    const ref = sc.text;
    const between = (least, most) => least + random() * (most - least);
    const frames = [];
    let t = 0;
    let i = 0;
    let session = null;
    let last = null;
    // The last typed key while the ghost is held to its next word, or null once it is not.
    let heldSince = null;

    // The pool offset the ghost shows to at `at`: the streamed words decoded by then, only the next
    // one while the writer is typing fast, and otherwise never less than it showed.
    const visibleEnd = (at) => {
      if (!session) return 0;
      const done = session.stream.filter(([, when]) => when <= at);
      let end = done.length === session.stream.length ? session.end : done.length ? done[done.length - 1][0] : session.start;
      end = Math.max(end, Math.min(session.shown || 0, session.end), session.start);
      if (heldSince !== null && at < heldSince + PAUSE_MS) {
        end = Math.min(end, session.start + nextUnit(session.pool.slice(session.start, session.end)).length);
      }
      return end;
    };
    const shownAt = (offset) => (session.stream.find(([end]) => end >= offset) || [0, 0])[1];
    const push = (at, action, extra) => {
      const end = visibleEnd(at);
      if (session) session.shown = Math.max(session.shown || 0, end);
      const ghost = session ? session.pool.slice(session.start, end) : "";
      const previous = frames[frames.length - 1];
      // A word decoded while the ghost is held to its next word changes nothing on screen.
      if (action === "stream" && previous && previous.ghost === ghost && previous.typed === ref.slice(0, i)) return;
      frames.push(Object.assign({ at, action, typed: ref.slice(0, i), ghost }, extra));
    };
    // Shows streamed words that arrive before `at`, and the rest of the ghost once the writer has
    // paused for `PAUSE_MS`.
    const advance = (at) => {
      const revealAt = heldSince === null ? Infinity : heldSince + PAUSE_MS;
      if (session) {
        const events = session.stream.filter(([end, when]) => when > t && when <= at && end > session.start).map(([, when]) => when);
        if (revealAt > t && revealAt <= at) events.push(revealAt);
        for (const when of events.sort((a, b) => a - b)) push(when, when === revealAt ? "reveal" : "stream");
      }
      if (revealAt <= at) heldSince = null;
      t = at;
    };
    const ask = (at) => {
      session = null;
      const answer = sc.screen[i];
      if (!answer || !/\S/.test(answer[0])) return;
      session = makeSession(answer, (sc.long || {})[i]);
      const ends = [];
      for (let o = 0; o < session.end;) {
        o += nextUnit(session.pool.slice(o, session.end)).length || session.end - o;
        ends.push(o);
      }
      const begin = at + 10;
      const span = answer[1];
      session.stream = ends.map((end, k) => [end, begin + span * (0.2 + 0.8 * (ends.length > 1 ? k / (ends.length - 1) : 1))]);
    };
    const used = (at) => {
      // A refill tops up a finished suggestion; one still streaming shows the extra words when its
      // last word arrives.
      if (refill(session) && session.stream[session.stream.length - 1][1] <= at) push(at, "refill");
      if (session.start >= session.end) ask(at);
    };

    while (i < ref.length) {
      const unit = session ? nextUnit(session.pool.slice(session.start, session.end)) : "";
      if (unit && LETTER.test(unit) && ref.startsWith(unit, i) && tabs(unit)) {
        const at = Math.max(t, shownAt(session.start + unit.length)) + (last === "tab" ? between(150, 205) : between(180, 220));
        advance(at);
        i += unit.length;
        session.start += unit.length;
        heldSince = null;
        push(at, "tab", { text: unit });
        last = "tab";
        used(at);
        continue;
      }
      const ch = ref[i];
      // Picking typing back up after a Tab takes a moment.
      const at = t + (last === "tab" ? between(120, 170) : ch === " " ? between(70, 100) : between(55, 110));
      advance(at);
      i += 1;
      last = "key";
      heldSince = at;
      if (session && session.pool[session.start] === ch) {
        session.start += 1;
        push(at, "through", { key: ch });
        used(at);
      } else {
        session = null;
        push(at, "type", { key: ch });
        ask(at);
      }
    }
    advance(t + 1000);
    return frames;
  }

  function seeded(seed) {
    return () => {
      seed = (seed * 16807) % 2147483647;
      return (seed - 1) / 2147483646;
    };
  }

  // ---------------------------------------------------------------------------------------------
  // Screen context: the same draft with and without the screen

  function setupContext() {
    const tabs = document.querySelectorAll("#context [data-tab]");
    const withEl = document.querySelector("[data-compare-with]");
    const withoutEl = document.querySelector("[data-compare-without]");
    const show = (id) => {
      tabs.forEach((t) => t.setAttribute("aria-selected", String(t.dataset.tab === id)));
      document.querySelectorAll("#context [data-panel]").forEach((p) => { p.hidden = p.dataset.panel !== id; });
      const sc = data.scenarios[id];
      const n = sc.text.indexOf(PAGE.context[id]) + PAGE.context[id].length;
      const panel = document.querySelector('#context [data-panel="' + id + '"]');
      const withAnswer = (sc.screen[n] || [""])[0];
      const withoutAnswer = (sc.none[n] || [""])[0];
      const typed = sc.text.slice(0, n);
      const marks = sharedWords(withAnswer, screenText(panel));
      markWindow(panel, marks);
      panel.querySelector("[data-field]").innerHTML = fieldHTML(sc.prefix, typed, withAnswer, { marks });
      const shortTyped = tail(sc.prefix + typed, 54);
      withEl.innerHTML = '<span class="typed">' + escapeHTML(shortTyped) + '</span><span class="ghost">' + markWords(withAnswer, marks) + "</span>";
      withoutEl.innerHTML = '<span class="typed">' + escapeHTML(shortTyped) + '</span><span class="ghost">' + (escapeHTML(withoutAnswer) || "<em>(nothing shown)</em>") + "</span>";
    };
    tabs.forEach((t) => t.addEventListener("click", () => show(t.dataset.tab)));
    show(tabs[0].dataset.tab);
  }

  // ---------------------------------------------------------------------------------------------
  // Stability: four moments of one suggestion

  function setupFilmstrip() {
    const list = document.querySelector("[data-filmstrip]");
    const id = list.dataset.filmstrip;
    const sc = data.scenarios[id];
    // Alternate Tab and typing a shown word through, to show that both keep the suggestion.
    let tabTurn = false;
    const frames = simulate(id, "screen", () => (tabTurn = !tabTurn));
    // Follow one suggestion through its life: when it appears, the first Tab, typing a word through,
    // and a refill adding a word at the end. Skip the first few words, where there is little to see.
    const picks = [];
    // Prefer a suggestion that starts at a word boundary.
    const order = frames.map((f, s) => s).filter((s) => frames[s].action === "show" && frames[s].typed.length >= 20)
      .sort((x, y) => Number(!frames[x].typed.endsWith(" ")) - Number(!frames[y].typed.endsWith(" ")) || x - y);
    for (const s of order) {
      if (picks.length) break;
      const life = [];
      for (let j = s + 1; j < frames.length && frames[j].action !== "show" && frames[j].action !== "type"; j += 1) life.push(frames[j]);
      const tab = life.findIndex((f) => f.action === "tab");
      const through = life.findIndex((f, k) => k > tab && f.action === "through" && (!life[k + 1] || life[k + 1].action !== "through"));
      const grown = life.findIndex((f, k) => k > through && f.action === "refill");
      if (tab < 0 || through < 0 || grown < 0) continue;
      const before = life[grown - 1];
      const added = life[grown].ghost.length - before.ghost.length;
      picks.push(
        { title: "It appears", note: Math.round(frames[s].ms) + " ms after the last key", frame: frames[s] },
        { title: "Tab takes one word", note: "“" + life[tab].text.trim() + "” is in; the rest stays put", frame: life[tab] },
        { title: "Or type it", note: "Same letters, same suggestion", frame: life[through] },
        { title: "More at the end", note: "“" + life[grown].ghost.slice(-added).trim() + "” joins from the same decode", frame: life[grown], added },
      );
    }
    list.innerHTML = picks.map((p) => '<li class="frame"><h3>' + p.title + "</h3><p>" + escapeHTML(p.note) + '</p><div class="field">' +
      fieldHTML("", tail(sc.prefix + p.frame.typed, 64), p.frame.ghost, { added: p.added }) + "</div></li>").join("");
  }

  // ---------------------------------------------------------------------------------------------
  // Steering: the first different letter brings a new suggestion

  function setupSteer() {
    const grid = document.querySelector("[data-steer]");
    grid.innerHTML = PAGE.steer.map(({ id, title, before, after }) => {
      const sc = data.scenarios[id];
      const from = sc.text.indexOf(before) + before.length;
      const to = sc.text.indexOf(after, from - before.length) + after.length;
      const [oldGhost] = sc.screen[from];
      const [newGhost, ms] = sc.screen[to];
      const typed = tail(sc.prefix + sc.text.slice(0, from), 44);
      const typedNew = sc.text.slice(from, to);
      return '<div class="steer"><h3>' + escapeHTML(title) + "</h3>" +
        '<div class="step"><span>Suggested</span><p>' + escapeHTML(typed) + '<span class="ghost">' + escapeHTML(oldGhost) + "</span></p></div>" +
        '<div class="step"><span>You type</span><p>' + escapeHTML(typed) + '<span class="typed-new">' + escapeHTML(typedNew.trimEnd()) + "</span></p></div>" +
        '<div class="step"><span>New</span><p>' + escapeHTML(typed) + escapeHTML(typedNew) + '<span class="ghost">' + escapeHTML(newGhost) +
        '</span><span class="ms">' + ms + " ms after the last key</span></p></div></div>";
    }).join("");
  }

  // ---------------------------------------------------------------------------------------------
  // Completion log illustration, from the demo sessions above

  function setupLog() {
    const rows = [];
    for (const id of PAGE.log) {
      const sc = data.scenarios[id];
      // Two suggestions made at word starts a third and two thirds into each sentence, coloured by
      // what the sentence went on to say.
      const starts = Object.keys(sc.screen).map(Number).filter((n) => n >= 20 && sc.text[n - 1] === " ").sort((x, y) => x - y);
      for (const n of [starts[Math.floor(starts.length / 3)], starts[Math.floor((2 * starts.length) / 3)]]) {
        if (n === undefined) continue;
        const frame = { typed: sc.text.slice(0, n), ghost: sc.screen[n][0], ms: sc.screen[n][1] };
        const next = sc.text.slice(frame.typed.length);
        let html = "";
        let offset = 0;
        let kept = true;
        for (let rest = frame.ghost; /\S/.test(rest);) {
          const unit = nextUnit(rest) || rest;
          kept = kept && next.startsWith(unit, offset);
          html += escapeHTML(unit.match(/^\s*/)[0]) + '<span class="part ' + (kept ? "kept" : "missed") + '">' + escapeHTML(unit.trim()) + "</span>";
          offset += unit.length;
          rest = rest.slice(unit.length);
        }
        rows.push('<li><span class="lat"><b>' + frame.ms + " ms</b>" + escapeHTML(sc.app) + '</span><span><span class="ctx">' +
          escapeHTML(tail(sc.prefix + frame.typed, 40)) + "</span>" + html + "</span></li>");
      }
    }
    document.querySelector("[data-log-rows]").innerHTML = rows.join("");
  }

  // ---------------------------------------------------------------------------------------------

  function setupTheme() {
    const button = document.querySelector(".theme-toggle");
    button.addEventListener("click", () => {
      const root = document.documentElement;
      const dark = root.dataset.theme ? root.dataset.theme === "dark" : window.matchMedia("(prefers-color-scheme: dark)").matches;
      root.dataset.theme = dark ? "light" : "dark";
      try { localStorage.setItem("tako-theme", root.dataset.theme); } catch (e) {}
    });
  }
  // ---------------------------------------------------------------------------------------------

  setupTheme();
  if (data) {
    document.querySelectorAll("[data-model-name]").forEach((el) => { el.textContent = data.model; });
    document.querySelectorAll("[data-commit]").forEach((el) => { el.textContent = data.commit ? "at " + data.commit : ""; });
    document.querySelectorAll(".live-demo").forEach(setupLive);
    setupContext();
    setupFilmstrip();
    setupSteer();
    setupLog();
  }
})();
