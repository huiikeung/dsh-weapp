import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import { runInNewContext } from 'node:vm';
import { strict as assert } from 'node:assert';
import { test } from 'node:test';
import { createHash } from 'node:crypto';

// ArkTS 的 `.ets` 文件用 node:module stripTypeScriptTypes 加载（与 conversation-feed.test.mjs 同款）。
const load = (p) => {
  let source = readFileSync(new URL(p, import.meta.url), 'utf8');
  return source
    .replace(/import[\\s\\S]*?from[^;]*;/g, '')
    .replace(/export\\s+(type\\s*)?\\{[^}]*\\};?/g, '')
    .replace(/export /g, '');
};
const sandbox = { Map, Set, Object, JSON, Number, Math, String, Array, Error, Date, console, RegExp, parseInt, isNaN };
runInNewContext([
  load('../src/main/ets/projection/GenuiSegments.ets'),
  load('../src/main/ets/projection/GenuiAction.ets'),
  ';globalThis.api = { GenuiBlockParser, GenuiSegmentState, GenuiActionCodec, GenuiActionType, decodeGenuiAction };'
].map((source) => stripTypeScriptTypes(source, { mode: 'transform' })).join(';'), sandbox);

const P = sandbox.api.GenuiBlockParser;
const S = sandbox.api.GenuiSegmentState;
const C = sandbox.api.GenuiActionCodec;
const T = sandbox.api.GenuiActionType;
const decodeGenuiAction = sandbox.api.decodeGenuiAction;

const NL = String.fromCharCode(10);
const CR = String.fromCharCode(13);
const TICK = String.fromCharCode(96);
const FENCE = TICK + TICK + TICK;

const fence = (tag, body) => FENCE + tag + NL + body + NL + FENCE;
const fenceOf = (count, tag, body) => TICK.repeat(count) + tag + NL + body + NL + TICK.repeat(count);
const artifact = () => '{"format":"dsh-genui","version":1,"spec":{"title":"Demo","items":[{"type":"text","content":"Hello"}]},"state":{},"presentation":{"locale":"en","theme":"light"}}';
const artifactWithItem = (item) => '{"format":"dsh-genui","version":1,"spec":{"title":"Demo","items":[' + item + ']},"state":{},"presentation":{"locale":"en","theme":"light"}}';
const isGenui = (segment) => segment !== null && typeof segment === 'object' && typeof segment.rawJson === 'string' && typeof segment.state === 'string';
const genuiSegments = (segments) => segments === null ? [] : segments.filter(isGenui);
const onlyGenui = (segments) => {
  assert.ok(segments !== null, 'expected parsed segments');
  const blocks = genuiSegments(segments);
  assert.equal(blocks.length, 1, 'expected a single GenUI block, got ' + blocks.length);
  return blocks[0];
};
const blockState = (raw) => onlyGenui(P.parseMessageSegments('m', fence('dsh-ui', raw))).state;
const action = (json) => C.decode(json, 'block');
const sha256 = (text) => createHash('sha256').update(text, 'utf8').digest('hex');

// ---------------------------------------------------------------------------
// 官方 spec / fence 识别
// ---------------------------------------------------------------------------

const officialSpecs = [
  '{"title":"KPI","items":[{"type":"grid","cols":2,"items":[{"type":"stat","label":"Revenue","value":"1.2M","delta":"+12.4%","spark":[3,5,4,8,6]},{"type":"progress","label":"Target","value":78,"valueLabel":"78%"}]}]}',
  '{"items":[{"type":"table","columns":["Option","Cost","Risk"],"rows":[["A","High","-5%"],["B","Low","+12%"]],"total":false}]}',
  '{"items":[{"type":"echart","title":"Trend","height":280,"preset":"line","data":[{"label":"Q1","value":30},{"label":"Q2","value":45}]}]}',
  '{"items":[{"type":"choices","title":"Deploy","prompt":"Select target","mode":"multi","max":2,"submit":"Confirm","action":"deploy-select","items":[{"label":"Staging","hint":"Fast","recommended":true},{"label":"Prod","hint":"Safe"}]},{"type":"input","id":"note","label":"Note","placeholder":"Optional"},{"type":"submit","label":"Submit","action":"submit-form"}]}'
];

test('official chat fence specs become READY normalized artifacts', () => {
  officialSpecs.forEach((spec, index) => {
    const markdown = 'Intro ' + index + NL + fence('dsh-ui', spec) + NL + 'Outro';
    const segments = P.parseMessageSegments('msg-' + index, markdown, true);
    assert.equal(segments.length, 3, 'spec #' + index + ' must split into 3 segments');
    assert.equal(segments[0].text, 'Intro ' + index + NL);
    assert.equal(segments[2].text, 'Outro');
    const block = segments[1];
    assert.ok(isGenui(block), 'spec #' + index + ' must yield a GenUI segment');
    assert.equal(block.id, 'msg-' + index + '-genui-0');
    assert.equal(block.state, S.READY);
    assert.ok(P.isValidArtifact(block.rawJson));
    assert.ok(block.rawJson.includes('"format":"dsh-genui"'));
    assert.ok(block.rawJson.includes('"version":1'));
    const parsed = JSON.parse(block.rawJson);
    assert.equal(parsed.format, 'dsh-genui');
    assert.equal(parsed.version, 1);
    assert.deepEqual(parsed.spec, JSON.parse(spec));
    assert.deepEqual(Object.keys(parsed), ['format', 'version', 'spec', 'state', 'presentation']);
    const expectedFence = fence('dsh-ui', spec) + NL;
    assert.equal(block.fallbackMarkdown, expectedFence);
    assert.equal(block.fallbackStart, markdown.indexOf(FENCE + 'dsh-ui'));
    assert.equal(block.fallbackEnd, markdown.indexOf(FENCE + 'dsh-ui') + expectedFence.length);
    assert.equal(block.contentVersion, sha256(block.rawJson));
    assert.equal(block.contentVersion.length, 64);
    assert.ok(/^[0-9a-f]{64}$/.test(block.contentVersion));
    assert.equal(block.interactive, true);
  });
});

test('tolerant official fence tags render READY', () => {
  const spec = '{"items":[{"type":"text","content":"Hello"}]}';
  for (const tag of ['dsh-ui>', 'DSH-UI', 'json dsh-ui', 'genui', 'json DSH-UI>', 'dsh-ui:']) {
    const block = onlyGenui(P.parseMessageSegments('m', fence(tag, spec), true));
    assert.equal(block.state, S.READY, 'tag ' + tag + ' should render READY');
  }
});

test('single block keeps surrounding markdown and fence fallback range', () => {
  const body = fence('dsh-ui', artifact());
  const markdown = 'Before' + NL + body + NL + 'After';
  const segments = P.parseMessageSegments('message-1', markdown);
  assert.equal(segments.length, 3);
  assert.equal(segments[0].text, 'Before' + NL);
  assert.equal(segments[2].text, 'After');
  const block = segments[1];
  assert.equal(block.id, 'message-1-genui-0');
  assert.equal(block.state, S.READY);
  assert.equal(block.rawJson, artifact());
  assert.ok(block.fallbackMarkdown.startsWith(FENCE + 'dsh-ui'));
  assert.equal(block.fallbackStart, 7);
  assert.equal(block.fallbackEnd, 7 + body.length + 1);
  assert.equal(P.isValidArtifact(block.rawJson), true);
});

test('consecutive backtick and tilde blocks parse independently', () => {
  const markdown = FENCE + 'genui' + NL + artifact() + NL + FENCE + NL + '~~~dsh-ui' + NL + artifact() + NL + '~~~';
  const blocks = genuiSegments(P.parseMessageSegments('m', markdown));
  assert.equal(blocks.length, 2);
  assert.equal(blocks.map((s) => s.id).join(','), 'm-genui-0,m-genui-1');
  assert.ok(blocks.every((s) => s.state === S.READY));
});

test('three consecutive blocks keep msg-genui-N ids', () => {
  const markdown = [0, 1, 2].map(() => fence('dsh-ui', '{"items":[{"type":"text","content":"Hi"}]}')).join(NL);
  const segments = P.parseMessageSegments('msg', markdown, true);
  const blocks = genuiSegments(segments);
  assert.equal(blocks.length, 3);
  assert.equal(blocks.map((s) => s.id).join(','), 'msg-genui-0,msg-genui-1,msg-genui-2');
  assert.ok(blocks.every((s) => s.state === S.READY));
  assert.ok(blocks.every((s) => s.interactive === true));
});

// ---------------------------------------------------------------------------
// 未闭合 / 非法 / 普通代码块
// ---------------------------------------------------------------------------

test('unclosed fence is STREAMING while live and INVALID when final', () => {
  const open = fence('dsh-ui', '{"items":[{"type":"text","content":"partial').split(NL + FENCE)[0];
  const streaming = onlyGenui(P.parseMessageSegments('m', open, false));
  assert.equal(streaming.state, S.STREAMING);
  assert.equal(streaming.rawJson, '');
  assert.equal(streaming.contentVersion, '');
  assert.equal(streaming.interactive, false);
  assert.equal(streaming.fallbackMarkdown, open);

  const finalDegraded = onlyGenui(P.parseMessageSegments('m', open, true));
  assert.equal(finalDegraded.state, S.INVALID);
  assert.equal(finalDegraded.rawJson, '');
  assert.equal(finalDegraded.fallbackMarkdown, open);
  assert.equal(finalDegraded.interactive, false);
});

test('invalid JSON and empty JSON fall back to original fence', () => {
  for (const body of ['{broken', '', 'null', '[]']) {
    const markdown = fence('dsh-ui', body);
    const block = onlyGenui(P.parseMessageSegments('m', markdown));
    assert.equal(block.state, S.INVALID, 'body ' + JSON.stringify(body));
    assert.equal(block.rawJson, '');
    assert.equal(block.contentVersion, '');
    assert.equal(block.fallbackMarkdown, markdown);
  }
});

test('candidate fences inside other code fences are ignored', () => {
  assert.equal(P.parseMessageSegments('m', '~~~markdown' + NL + fence('dsh-ui', 'not-json') + NL + '~~~'), null);
  assert.equal(P.parseMessageSegments('m', '    ' + FENCE + 'dsh-ui' + NL + '{}' + NL + '    ' + FENCE), null);
  assert.equal(P.parseMessageSegments('m', 'ordinary prose only'), null);
  assert.equal(P.parseMessageSegments('m', 'hello dsh-ui world'), null);
});

test('ordinary json code fences are not mistaken for GenUI blocks', () => {
  const body = artifact();
  const plainJson = 'genui docs' + NL + FENCE + 'json' + NL + body + NL + FENCE;
  assert.equal(P.parseMessageSegments('m', plainJson), null);

  const jsonPart = 'Look' + NL + FENCE + 'json' + NL + body + NL + FENCE + NL + 'Then' + NL;
  const mixed = jsonPart + fence('dsh-ui', '{"items":[{"type":"text","content":"Hi"}]}');
  const segments = P.parseMessageSegments('m', mixed, true);
  assert.equal(genuiSegments(segments).length, 1);
  assert.equal(segments[0].text, jsonPart);
  assert.equal(genuiSegments(segments)[0].state, S.READY);
});

test('closing fence must match character and length', () => {
  assert.equal(onlyGenui(P.parseMessageSegments('m', fenceOf(4, 'dsh-ui', artifact()))).state, S.READY);
  const shorter = onlyGenui(P.parseMessageSegments('m', fenceOf(4, 'dsh-ui', artifact()).substring(0, fenceOf(4, 'dsh-ui', artifact()).length - 1)));
  assert.equal(shorter.state, S.STREAMING);
  const wrongCharacter = onlyGenui(P.parseMessageSegments('m', FENCE + 'dsh-ui' + NL + artifact() + NL + '~'.repeat(3)));
  assert.equal(wrongCharacter.state, S.STREAMING);
});

// ---------------------------------------------------------------------------
// artifact 校验 / 限流
// ---------------------------------------------------------------------------

test('rejects malformed envelope, state and bad containers', () => {
  assert.equal(P.isValidArtifact(artifact()), true);
  assert.equal(P.isValidArtifact(artifact().replace('"dsh-genui"', '"other"')), false);
  assert.equal(P.isValidArtifact(artifact().replace('"version":1', '"version":2')), false);
  assert.equal(P.isValidArtifact(artifact().replace('"version":1', '"version":"1"')), false);
  assert.equal(P.isValidPayload(artifact().replace('"dsh-genui"', '"other"')), false);
  assert.equal(P.isValidArtifact(artifact().replace('"state":{}', '"state":[]')), false);
  assert.equal(P.isValidArtifact(artifact().replace('"state":{}', '"state":null')), false);
  assert.equal(P.isValidArtifact(artifact().replace('"state":{}', '"state":{"locked":"true"}')), false);
  assert.equal(P.isValidPayload('{"items":[{"type":"text","content":"Hi"}],"state":[]}'), false);
  assert.equal(P.isValidArtifact('{}'), false);
  assert.equal(P.isValidArtifact('[1,2,3]'), false);
  assert.equal(P.isValidArtifact('not-json'), false);
  assert.equal(P.isValidArtifact(''), false);
  assert.equal(P.isValidArtifact('   '), false);
});

test('validates nested node containers', () => {
  const cases = [
    ['{"type":"card","items":{}}', false],
    ['{"type":"row","items":"bad"}', false],
    ['{"type":"tabs","tabs":[{"label":"A","items":"bad"}]}', false],
    ['{"type":"accordion","items":[{"title":"A","items":{}}]}', false],
    ['{"type":"list","items":{}}', false],
    ['{"type":"table","columns":["A"],"rows":[["1"]],"details":{}}', false],
    ['{"type":"tabs","tabs":[{"label":"Empty"}]}', true],
    ['{"type":"list","items":["plain",{"title":"Record","desc":"Description"},{"type":"card","items":[{"type":"text","content":"Nested"}]}]}', true],
    ['{"type":"list","items":[{"type":"script","content":"bad"}]}', false],
    ['{"type":"table","columns":["Name"],"rows":[["Ada"]],"details":[null,[{"type":"text","content":"Detail"}]]}', true],
    ['{"type":"table","columns":["Name"],"rows":[["Ada"]],"details":[[{"type":"script","content":"bad"}]]}', false],
    ['{"type":"tabs","tabs":[{"title":"Tab","items":[{"type":"text","content":"Tab body"}]}]}', true],
    ['{"type":"accordion","items":[{"title":"Section","items":[{"type":"text","content":"Section body"}]}]}', true]
  ];
  for (const pair of cases) {
    assert.equal(P.isValidArtifact(artifactWithItem(pair[0])), pair[1], 'nested case: ' + pair[0]);
  }
});

test('unbundled engines fail closed', () => {
  assert.equal(P.isValidArtifact(artifact().replace('"type":"text"', '"type":"script"')), false);
  assert.equal(P.isValidPayload('{"items":[{"type":"mermaid","code":"graph TD A to B"}]}'), false);
  assert.equal(P.isValidPayload('{"items":[{"type":"scene3d","meshes":[{"shape":"box"}]}]}'), false);
  const single = onlyGenui(P.parseMessageSegments('m', fence('dsh-ui', '{"type":"mermaid","code":"graph TD"}'), true));
  assert.equal(single.state, S.INVALID);
  const scene = onlyGenui(P.parseMessageSegments('m', fence('dsh-ui', '{"items":[{"type":"scene3d","meshes":[]}]}'), true));
  assert.equal(scene.state, S.INVALID);
});

test('limits: markdown size, block count, JSON chars and depth', () => {
  assert.equal(P.parseMessageSegments('m', 'x'.repeat(P.MAX_MARKDOWN_CHARS + 1) + ' dsh-ui'), null);
  assert.equal(P.parseMessageSegments('m', 'x'.repeat(P.MAX_MARKDOWN_CHARS + 1)), null);

  const sixteen = [];
  for (let i = 0; i < P.MAX_BLOCKS; i += 1) {
    sixteen.push(fence('dsh-ui', '{}') + NL);
  }
  assert.equal(genuiSegments(P.parseMessageSegments('m', sixteen.join(''))).length, P.MAX_BLOCKS);
  sixteen.push(fence('dsh-ui', '{}') + NL);
  assert.equal(P.parseMessageSegments('m', sixteen.join('')), null);

  const hugeSpec = '{"items":[{"type":"text","content":"' + 'x'.repeat(P.MAX_JSON_CHARS) + '"}]}';
  assert.ok(hugeSpec.length > P.MAX_JSON_CHARS);
  const hugeClosed = fence('dsh-ui', hugeSpec);
  const hugeBlock = onlyGenui(P.parseMessageSegments('m', hugeClosed));
  assert.equal(hugeBlock.state, S.INVALID);
  assert.equal(hugeBlock.rawJson, '');
  assert.equal(hugeBlock.fallbackMarkdown, '');
  assert.equal(P.fallbackMarkdown(hugeBlock, hugeClosed), hugeClosed);

  const hugeUnclosed = FENCE + 'dsh-ui' + NL + hugeSpec;
  assert.equal(onlyGenui(P.parseMessageSegments('m', hugeUnclosed)).state, S.STREAMING);

  const deep = '['.repeat(P.MAX_JSON_DEPTH + 1) + '0' + ']'.repeat(P.MAX_JSON_DEPTH + 1);
  assert.equal(blockState(deep), S.INVALID);

  const nested63 = '['.repeat(63) + '0' + ']'.repeat(63);
  const borderline = '{"items":[{"type":"text","content":"Hi"}],"metadata":' + nested63 + '}';
  assert.equal(blockState(borderline), S.INVALID, 'wrapping pushes depth over the limit');
});

// ---------------------------------------------------------------------------
// CRLF / 单组件根 / 归一化 / contentVersion
// ---------------------------------------------------------------------------

test('parses CRLF and preserves fence line endings', () => {
  const markdown = 'Before' + CR + NL + TICK.repeat(4) + 'dsh-ui' + CR + NL + artifact() + CR + NL + TICK.repeat(4) + CR + NL + 'After';
  const segments = P.parseMessageSegments('m', markdown);
  assert.equal(segments[0].text, 'Before' + CR + NL);
  assert.equal(segments[2].text, 'After');
  const block = segments[1];
  assert.equal(block.state, S.READY);
  assert.equal(block.rawJson, artifact());
  assert.ok(block.fallbackMarkdown.startsWith(TICK.repeat(4) + 'dsh-ui' + CR + NL));
  assert.ok(block.fallbackMarkdown.endsWith(CR + NL + TICK.repeat(4) + CR + NL));
});

test('single component roots normalize and hoist title', () => {
  const bareText = '{"type":"text","content":"Hello"}';
  const bareSteps = '{"type":"steps","items":[{"title":"One"},{"title":"Two"}]}';
  const wrappedSingle = '{"format":"dsh-genui","version":1,"spec":{"type":"text","content":"Hello wrapped"},"state":{},"presentation":{"locale":"zh","theme":"dark"}}';
  for (const body of [bareText, bareSteps, wrappedSingle]) {
    const block = onlyGenui(P.parseMessageSegments('m', fence('dsh-ui', body), true));
    assert.equal(block.state, S.READY);
    assert.equal(block.interactive, true);
    assert.ok(P.isValidArtifact(block.rawJson));
    assert.ok(block.rawJson.includes('"items":['));
  }
  const wrappedParsed = JSON.parse(onlyGenui(P.parseMessageSegments('m', fence('dsh-ui', wrappedSingle), true)).rawJson);
  assert.deepEqual(wrappedParsed.spec, { items: [{ type: 'text', content: 'Hello wrapped' }] });

  const titledSteps = '{"type":"steps","title":"Synthetic workflow title","items":[{"title":"First"}]}';
  const wrappedTitledSteps = '{"format":"dsh-genui","version":1,"spec":' + titledSteps + ',"state":{},"presentation":{"locale":"en","theme":"light"}}';
  for (const body of [titledSteps, wrappedTitledSteps]) {
    const block = onlyGenui(P.parseMessageSegments('m', fence('dsh-ui', body), true));
    assert.equal(block.state, S.READY);
    const parsed = JSON.parse(block.rawJson);
    assert.equal(parsed.spec.title, 'Synthetic workflow title');
    assert.equal(parsed.spec.items.length, 1);
    assert.equal(parsed.spec.items[0].title, undefined, 'hoisted title must be removed from steps node');
    assert.equal(parsed.spec.items[0].items[0].title, 'First');
  }

  const callout = '{"type":"callout","tone":"info","title":"Heads up","content":"Watch out"}';
  const calloutParsed = JSON.parse(onlyGenui(P.parseMessageSegments('m', fence('dsh-ui', callout), true)).rawJson);
  assert.equal(calloutParsed.spec.title, undefined, 'callout title must stay on the component');
  assert.equal(calloutParsed.spec.items[0].title, 'Heads up');
});

test('normalizes top-level state and presentation, strips extra spec keys', () => {
  const payload = '{"items":[{"type":"text","content":"Hi"}],"panel":{"x":1},"append":true,"state":{"answers":{"q":"A"}},"presentation":{"locale":"zh","theme":"dark"}}';
  const parsed = JSON.parse(onlyGenui(P.parseMessageSegments('m', fence('dsh-ui', payload), true)).rawJson);
  assert.equal(parsed.format, 'dsh-genui');
  assert.equal(parsed.version, 1);
  assert.deepEqual(parsed.state, { answers: { q: 'A' } });
  assert.deepEqual(parsed.presentation, { locale: 'zh', theme: 'dark' });
  assert.equal(parsed.spec.panel, undefined);
  assert.equal(parsed.spec.append, undefined);
  assert.equal(parsed.spec.state, undefined);
  assert.equal(parsed.spec.presentation, undefined);
  assert.deepEqual(parsed.spec.items, [{ type: 'text', content: 'Hi' }]);

  const defaults = JSON.parse(onlyGenui(P.parseMessageSegments('m', fence('dsh-ui', '{"items":[{"type":"text","content":"Hi"}]}'), true)).rawJson);
  assert.deepEqual(defaults.state, {});
  assert.deepEqual(defaults.presentation, { locale: 'en', theme: 'light' });

  assert.equal(blockState('{"items":[{"type":"text","content":"Hi"}],"presentation":{"locale":"fr"}}'), S.INVALID);
  assert.equal(blockState('{"items":[{"type":"text","content":"Hi"}],"presentation":{"theme":"blue"}}'), S.INVALID);
  assert.equal(blockState('{"items":[{"type":"text","content":"Hi"}],"presentation":[]}'), S.INVALID);
  assert.equal(P.isValidPayload('{"items":[{"type":"text","content":"Hi"}],"state":{"answers":{"q":1}}}'), false);
});

test('contentVersion is lowercase SHA-256 hex and interactive follows isFinal', () => {
  const body = fence('dsh-ui', artifact());
  const finalBlock = onlyGenui(P.parseMessageSegments('m', body, true));
  const previewBlock = onlyGenui(P.parseMessageSegments('m', body, false));
  assert.equal(finalBlock.interactive, true);
  assert.equal(previewBlock.interactive, false);
  assert.equal(previewBlock.state, S.READY);
  assert.equal(finalBlock.contentVersion, previewBlock.contentVersion);
  assert.equal(finalBlock.contentVersion, sha256(finalBlock.rawJson));
  assert.equal(P.contentVersion('abc'), 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad');
  assert.equal(P.contentVersion(''), 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855');

  const unicodeSpec = '{"items":[{"type":"text","content":"你好，世界 ' + String.fromCharCode(0xd83c, 0xdf0f) + '"}]}';
  const unicodeBlock = onlyGenui(P.parseMessageSegments('m', fence('dsh-ui', unicodeSpec), true));
  assert.equal(unicodeBlock.state, S.READY);
  assert.equal(unicodeBlock.contentVersion, sha256(unicodeBlock.rawJson));
});

// ---------------------------------------------------------------------------
// 增量 parseAppend
// ---------------------------------------------------------------------------

test('incremental append handles EOF closing fence and following markdown', () => {
  const open = FENCE + 'dsh-ui' + CR + NL + artifact();
  const parsed = P.parseMessageSegments('m', open);
  assert.equal(parsed.length, 1);
  assert.equal(parsed[0].state, S.STREAMING);
  assert.equal(P.parseAppendSegments('m', open, '', parsed), parsed);

  const unchanged = P.parseAppendSegments('m', open, ' ', parsed);
  assert.equal(unchanged, parsed);

  const ready = P.parseAppendSegments('m', open + ' ', CR + NL + TICK + TICK + TICK, parsed);
  assert.equal(ready.length, 1);
  assert.equal(ready[0].state, S.READY);
  assert.equal(ready[0].fallbackMarkdown.endsWith(NL), false);

  const readyText = open + ' ' + CR + NL + TICK + TICK + TICK;
  const withTail = P.parseAppendSegments('m', readyText, CR + NL + 'After', ready);
  assert.equal(withTail.length, 2);
  assert.equal(withTail[1].text, 'After');

  const extended = P.parseAppendSegments('m', readyText + CR + NL + 'After', ' later', withTail);
  assert.equal(extended.length, 2);
  assert.equal(extended[1].text, 'After later');
});

test('consecutive streaming blocks transition independently', () => {
  const first = fence('dsh-ui', artifact()) + NL;
  const open = first + FENCE + 'genui' + NL + artifact();
  const streaming = P.parseMessageSegments('m', open);
  const streamingBlocks = genuiSegments(streaming);
  assert.equal(streamingBlocks.map((s) => s.state).join(','), 'READY,STREAMING');
  const ready = P.parseAppendSegments('m', open, NL + TICK + TICK + TICK, streaming);
  const readyBlocks = genuiSegments(ready);
  assert.equal(readyBlocks.map((s) => s.id).join(','), 'm-genui-0,m-genui-1');
  assert.ok(readyBlocks.every((s) => s.state === S.READY));
});

// ---------------------------------------------------------------------------
// action codec
// ---------------------------------------------------------------------------

test('action codec preserves choices, toggle, slider, button and same-named form fields', () => {
  const choicesPayload = { type: 'choices', question: 'Plan?', selected: ['Pro', 'Team'], mode: 'multi' };
  const choices = action(JSON.stringify({ version: 1, action: 'choose-plan', payload: choicesPayload }));
  assert.equal(choices.type, T.SEND_MESSAGE);
  assert.equal(choices.action, 'choose-plan');
  assert.equal(choices.blockId, 'block');
  assert.ok(choices.text.startsWith('[genui-action] choose-plan '));
  assert.ok(choices.text.includes('"selected":["Pro","Team"]'));
  assert.ok(choices.text.includes('"mode":"multi"'));
  assert.equal(choices.payloadJson, JSON.stringify(choicesPayload));

  const toggle = action(JSON.stringify({ version: 1, action: 'toggle-alerts', payload: { type: 'switch', checked: true } }));
  assert.ok(toggle.text.includes('toggle-alerts'));
  assert.ok(toggle.text.includes('"checked":true'));

  const slider = action(JSON.stringify({ version: 1, action: 'set-temp', payload: { type: 'slider', value: 0.7, id: 'temperature' } }));
  assert.ok(slider.text.includes('set-temp'));
  assert.ok(slider.text.includes('"value":0.7'));
  assert.ok(slider.text.includes('"id":"temperature"'));

  const button = action(JSON.stringify({ version: 1, action: 'continue-flow', payload: { type: 'button', label: 'Continue' } }));
  assert.ok(button.text.includes('continue-flow'));
  assert.ok(button.text.includes('"label":"Continue"'));

  const submit = action(JSON.stringify({
    version: 1,
    action: 'submit-quiz',
    payload: { type: 'submit', answers: { topic: 'AnswerValue' }, fields: { topic: 'FieldValue', tags: ['a', 'b'] } }
  }));
  assert.ok(submit.text.includes('"answers":{"topic":"AnswerValue"}'));
  assert.ok(submit.text.includes('"fields":{"topic":"FieldValue","tags":["a","b"]}'));

  const empty = action(JSON.stringify({ version: 1, action: 'send', payload: {} }));
  assert.equal(empty.text, '[genui-action] send');
});

test('action codec decodes copy, expand and details actions', () => {
  const copy = action(JSON.stringify({ version: 1, action: 'copy', payload: { text: 'copy me' } }));
  assert.equal(copy.type, T.COPY_TEXT);
  assert.equal(copy.text, 'copy me');
  assert.equal(copy.blockId, 'block');

  const copyText = action(JSON.stringify({ version: 1, action: 'copy-text', payload: { value: 'v' } }));
  assert.equal(copyText.type, T.COPY_TEXT);
  assert.equal(copyText.text, 'v');

  const expand = action(JSON.stringify({ version: 1, action: 'expand', payload: { details: { count: 2 } } }));
  assert.equal(expand.type, T.EXPAND_DETAILS);
  assert.equal(expand.details, '{"count":2}');

  const expandAlias = action(JSON.stringify({ version: 1, action: 'expand-details', payload: { details: [1, 2] } }));
  assert.equal(expandAlias.type, T.EXPAND_DETAILS);
  assert.equal(expandAlias.details, '[1,2]');

  const detailsFallback = action(JSON.stringify({ version: 1, action: 'details', payload: { text: 'visible' } }));
  assert.equal(detailsFallback.type, T.EXPAND_DETAILS);
  assert.equal(detailsFallback.details, 'visible');
});

test('action codec fails closed', () => {
  assert.equal(action('not-json'), null);
  assert.equal(action(''), null);
  assert.equal(action('   '), null);
  assert.equal(action('[]'), null);
  assert.equal(action(JSON.stringify({ version: 2, action: 'send', payload: {} })), null);
  assert.equal(action(JSON.stringify({ version: '1', action: 'send', payload: {} })), null);
  assert.equal(action(JSON.stringify({ action: 'send', payload: {} })), null);
  assert.equal(action(JSON.stringify({ version: 1, action: '', payload: {} })), null);
  assert.equal(action(JSON.stringify({ version: 1, action: 'line1' + NL + 'line2', payload: {} })), null);
  assert.equal(action(JSON.stringify({ version: 1, action: 'copy', payload: {} })), null);
  assert.equal(action(JSON.stringify({ version: 1, action: 'copy' })), null);
  assert.equal(action(JSON.stringify({ version: 1, action: 'send' })), null);
  assert.equal(action(JSON.stringify({ version: 1, action: 'send', payload: [] })), null);
  assert.equal(action('x'.repeat(C.MAX_ACTION_CHARS + 1)), null);
  const nested = '['.repeat(40) + '0' + ']'.repeat(40);
  assert.equal(action('{"version":1,"action":"send","payload":{"value":' + nested + '}}'), null);
  const tooLargePayload = JSON.stringify({ version: 1, action: 'send', payload: { text: 'x'.repeat(C.MAX_PAYLOAD_CHARS) } });
  assert.equal(action(tooLargePayload), null);
  assert.equal(C.decode(JSON.stringify({ version: 1, action: 'send', payload: {} }), ''), null);
  assert.equal(C.decode(JSON.stringify({ version: 1, action: 'send', payload: {} }), 'b'.repeat(513)), null);
  const noBlock = C.decode(JSON.stringify({ version: 1, action: 'send', payload: {} }), null);
  assert.equal(noBlock.blockId, '');
});

test('action codec prevents slash command injection and exposes decodeGenuiAction', () => {
  const slash = action(JSON.stringify({ version: 1, action: '/compact', payload: { text: '/compact' } }));
  assert.equal(slash.type, T.SEND_MESSAGE);
  assert.equal(slash.text.trimStart().startsWith('/'), false);
  assert.ok(slash.text.startsWith('[genui-action] /compact '));

  const rawJson = JSON.stringify({ version: 1, action: 'copy', payload: { text: 'hello' } });
  const direct = decodeGenuiAction(rawJson, 'block-1');
  assert.equal(direct.type, T.COPY_TEXT);
  assert.equal(direct.text, 'hello');
  assert.equal(direct.blockId, 'block-1');
  assert.equal(decodeGenuiAction('not-json', 'block-1'), null);
});

test('constants mirror the Kotlin reference', () => {
  assert.equal(P.MAX_MARKDOWN_CHARS, 2000000);
  assert.equal(P.MAX_JSON_CHARS, 512000);
  assert.equal(P.MAX_INLINE_FALLBACK_CHARS, 32768);
  assert.equal(P.MAX_BLOCKS, 16);
  assert.equal(P.MAX_JSON_DEPTH, 64);
  assert.equal(P.MAX_JSON_CONTAINERS, 20000);
  assert.equal(P.MAX_JSON_ELEMENTS, 20000);
  assert.equal(C.MAX_ACTION_CHARS, 16384);
  assert.equal(C.MAX_ACTION_NAME_CHARS, 128);
  assert.equal(C.MAX_TEXT_CHARS, 8192);
  assert.equal(C.MAX_PAYLOAD_CHARS, 7000);
  assert.equal(S.STREAMING, 'STREAMING');
  assert.equal(S.READY, 'READY');
  assert.equal(S.INVALID, 'INVALID');
  assert.equal(T.SEND_MESSAGE, 'SEND_MESSAGE');
  assert.equal(T.COPY_TEXT, 'COPY_TEXT');
  assert.equal(T.EXPAND_DETAILS, 'EXPAND_DETAILS');
});
