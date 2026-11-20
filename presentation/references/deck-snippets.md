# Deck snippets

Use these classes instead of inline styles. Each block is a complete pattern. Copy it and change the text.

## Lead sentence

```html
<p class="lede">State the point in one or two sentences.</p>
```

Code blocks are always visible and are not clickable. Split long excerpts
across slides instead of adding a popup.

## Two columns: code beside bullets, or done beside next

```html
<div class="cols">
  <pre class="code-block"><code class="language-python">...</code></pre>
  <ul>
    <li>Point one.</li>
    <li>Point two.</li>
  </ul>
</div>
```

## Cards: independent facts, each with a title

Use `rail good|bad|warn|info` for a status stripe, or `tone-a` to `tone-e` for one colour per actor. Use `cards three` for three columns.

```html
<div class="cards">
  <div class="card rail good">
    <div class="card-head"><span class="card-title">Claude Code CLI</span><span class="chip chip-good">Works</span></div>
    <div class="card-body">One complete idea.</div>
    <div class="card-foot"><b>claude -p</b> "ok" → ok</div>
  </div>
  <div class="card tone-a"><div class="card-head"><span class="card-title">Inside the container</span></div><div class="card-body">One complete idea.</div></div>
</div>
```

## Chips, callouts, stats

```html
<span class="chip chip-good">Works</span> <span class="chip chip-warn">Partial</span> <span class="chip chip-bad">Denied</span> <span class="chip chip-info">Recommended</span>
<div class="note-box warn"><span class="note-title">Caveat</span>Text. Variants: warn, decision, good, or plain.</div>
<div class="stat-row"><div class="stat-card"><div class="stat-value">~15</div><div class="stat-label">what was measured</div></div></div>
```

## Flow: a sequence of steps with actors

Give each step a `tone-a` to `tone-e` class. Keep the same tone for the same actor across the deck.

```html
<div class="flow">
  <div class="flow-step tone-a"><div class="card-label">1 &middot; Frontend</div><span class="node-main">Sends the schema</span></div>
  <div class="flow-arrow"></div>
  <div class="flow-step tone-b"><div class="card-label">2 &middot; Python</div><span class="node-main">Checks the input</span></div>
</div>
```

## Ledger: labelled rows of flows

```html
<div class="legend"><span><i class="tone-a"></i>Browser</span><span><i class="tone-b"></i>API</span></div>
<div class="ledger">
  <div class="ledger-row">
    <div class="ledger-stage"><span>01</span><strong>Today</strong></div>
    <div class="flow"> ...flow-step and flow-arrow... </div>
  </div>
</div>
```

## Steps: numbered phases

```html
<div class="steps">
  <div class="step now">
    <div class="step-n">1<small>Now</small></div>
    <div><h3>Title <span class="chip chip-info">Recommended</span></h3><ul><li>Point.</li></ul></div>
    <div class="step-out">What this gives you.</div>
  </div>
</div>
```

## Table with result colours

```html
<div class="table-card"><table>
  <thead><tr><th>Input</th><th>Result</th></tr></thead>
  <tbody><tr><td class="key">json_schema</td><td class="res good">works</td></tr></tbody>
</table></div>
```

Keep a flow to six steps or fewer. Split longer sequences across slides.

## Compare: before and after

```html
<div class="compare">
  <div><span class="chip chip-warn">Before</span><pre class="code-block"><code>...</code></pre></div>
  <div><span class="chip chip-good">After</span><pre class="code-block"><code>...</code></pre></div>
</div>
```

## Code that might be wide

Break long lines in the source. A cut-off code line is a verification failure the checks may miss.

