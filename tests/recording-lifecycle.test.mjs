// Run with: node --test tests/recording-lifecycle.test.mjs
// Exercise the QML functions with controlled process completion, and execute
// their file-management shell commands against temporary runtime directories.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync, mkdirSync, mkdtempSync, statSync, writeFileSync, existsSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { spawn, spawnSync } from 'node:child_process';
import { once } from 'node:events';
import vm from 'node:vm';

const source = readFileSync(new URL('../Whisperer.qml', import.meta.url), 'utf8');
const settings = readFileSync(new URL('../WhispererSettings.qml', import.meta.url), 'utf8');
const Parakeet = vm.createContext();
vm.runInContext(readFileSync(new URL('../scripts/parakeet.js', import.meta.url), 'utf8'), Parakeet);
function harness() {
    const pending = [], detached = [];
    const context = vm.createContext({
        console, sessionDir: '', sessionBackend: '', startGeneration: 0, shuttingDown: false,
        translateToEnglish: false, whisperUseGpu: false,
        instanceId: 'test', backend: 'whisper.cpp', whisperBin: '/missing/bin',
        modelPath: '/model.bin', fwModelsDir: '/models', ctModel: 'base.en',
        Parakeet,
        parakeetModel: 'parakeet-tdt-0.6b-v3',
        parakeetModelDir: '/parakeet-models/parakeet-tdt-0.6b-v3',
        parakeetServerUrl: 'ws://127.0.0.1:6006', parakeetServerFallback: false,
        parakeetRemoveHesitations: false, parakeetFormatEnglishNumbers: false,
        parakeetClientScript: '/plugin/scripts/sherpa-ws-client.py',
        recordingPath: '/runtime/recording.wav',
        serverUrl: 'http://127.0.0.1:8910', activeAiKey: 'test-key',
        aiSession: false, sttState: 'idle', overlayActive: false,
        history: [], snippets: [], copyText: false, typeText: false,
        errorResetTimer: { stop() {}, restart() {} }, doneLingerTimer: { restart() {} },
        playCue() {}, checkPreflight() {}, pushHistory() {},
        recorder: { running: false, signal() {} }, transcriber: { running: false }, restoreMedia() {},
        Proc: { runCommand(id, command, callback) { pending.push({ id, command, callback }); } },
        Quickshell: { execDetached(command) { detached.push(command); } },
    });
    context.root = context;
    for (const name of ['levelMonitorCommand', 'cleanupSession', 'removeSessionDirectory', 'resolveLocalBackend', 'probeBackend',
        'startRecording', 'cancelRecording', 'finishCancel', 'deliver', 'noSpeech',
        'fail', 'enterAiError', 'cancelAiError', 'fallbackToLocal', 'checkPreflight', 'fasterWhisperCommand',
        'startLocalTranscription', 'finishLocalTranscription', 'handleTranscript', 'matchSnippet', 'normalizePhrase',
        'hasSpeechChars', 'isSpeechChar', 'parakeetCommand', 'parakeetServerCommand', 'parseLocalOutput',
        'duckMedia', 'restoreMedia', 'ensureAecModule', 'stateLabel', 'modelNameFor', 'whisperCppCommand']) {
        const match = source.match(new RegExp(`^    function ${name}\\([^]*?^    }`, 'm'));
        assert.ok(match, `missing QML function ${name}`);
        vm.runInContext(match[0], context);
    }
    context.beginRecording = () => { context.sttState = 'recording'; };
    return { context, pending, detached };
}
function run(command, env = {}) {
    return spawnSync(command[0], Array.from(command.slice(1)), {
        encoding: 'utf8', env: { ...process.env, ...env },
    });
}

test('IPC start probes current backend even when cached readiness is false', () => {
    const { context: c, pending } = harness();
    c.localReady = false;
    c.startRecording(false);
    assert.equal(c.sttState, 'preparing');
    assert.equal(pending.length, 1);
    assert.equal(pending[0].command[0], 'sh');
    pending.shift().callback('/found/whisper-cli\n', 0);
    assert.equal(c.whisperBin, '/found/whisper-cli');
    assert.equal(pending.length, 1);
    pending.shift().callback('/runtime/whisperer.unique\n', 0);
    assert.equal(c.sttState, 'recording');
    assert.equal(c.sessionDir, '/runtime/whisperer.unique');
});

test('cancelled preparation cannot start a later recording or leak its directory', () => {
    const { context: c, pending, detached } = harness();
    c.startRecording(true);
    const first = pending.shift();
    c.cancelRecording();
    c.startRecording(true);
    first.callback('/runtime/whisperer.old\n', 0);
    assert.equal(c.sttState, 'preparing');
    assert.equal(c.sessionDir, '');
    assert.equal(detached.at(-1).at(-1), '/runtime/whisperer.old');
    pending.shift().callback('/runtime/whisperer.new\n', 0);
    assert.equal(c.sessionDir, '/runtime/whisperer.new');
});

test('backend failure never opens the microphone', () => {
    const { context: c, pending } = harness();
    c.checkPreflight = () => {};
    c.startRecording(false);
    pending.shift().callback('', 1);
    assert.equal(c.sttState, 'error');
    assert.equal(c.recorder.running, false);
    assert.equal(pending.length, 0);
});

test('runtime directories are unique and private, and quoted paths clean up safely', () => {
    const runtime = mkdtempSync(join(tmpdir(), "whisperer-test 'quoted-"));
    try {
        const { context: c, pending, detached } = harness();
        c.startRecording(true);
        const cmd = pending.shift().command;
        const a = run(cmd, { XDG_RUNTIME_DIR: runtime });
        const b = run(cmd, { XDG_RUNTIME_DIR: runtime });
        assert.equal(a.status, 0, a.stderr);
        assert.equal(b.status, 0, b.stderr);
        const first = a.stdout.trim(), second = b.stdout.trim();
        assert.notEqual(first, second);
        assert.equal(statSync(first).mode & 0o777, 0o700);
        assert.equal(run(cmd, { XDG_RUNTIME_DIR: '' }).status > 0, true);
        c.sessionDir = first;
        writeFileSync(join(first, 'recording.wav'), 'private audio');
        c.cleanupSession();
        assert.equal(c.sessionDir, '');
        assert.equal(run(detached.at(-1)).status, 0);
        assert.equal(existsSync(first), false);
        assert.equal(existsSync(second), true);
    } finally { rmSync(runtime, { recursive: true, force: true }); }
});

test('terminal outcomes clean audio, while AI fallback retains it until cancelled', () => {
    for (const action of ['deliver', 'noSpeech', 'fail', 'finishCancel']) {
        const { context: c, detached } = harness();
        c.sessionDir = '/runtime/whisperer.take';
        c[action]('result');
        assert.equal(c.sessionDir, '', action);
        assert.equal(detached.at(-1).at(-1), '/runtime/whisperer.take', action);
    }
    const { context: c, detached } = harness();
    c.sessionDir = '/runtime/whisperer.take';
    c.enterAiError('network failure');
    assert.equal(c.sessionDir, '/runtime/whisperer.take');
    assert.equal(detached.length, 0);
    c.cancelAiError();
    assert.equal(c.sessionDir, '');
});

test('widget probes server only when selected, with no periodic preflight timer', () => {
    const { context: c, pending } = harness();
    c.detectBackends = () => {};
    c.checkPreflight();
    assert.equal(pending.some(p => p.command[0] === 'curl'), false);
    pending.length = 0;
    c.backend = 'whisper-server';
    c.checkPreflight();
    assert.equal(pending.filter(p => p.command[0] === 'curl').length, 1);
    assert.equal(source.includes('id: preflightTimer'), false);
});

test('model swap passes the path literally and never changes service files', () => {
    const pending = [];
    const c = vm.createContext({
        modelFullPath: () => '/models/a;type=text & b.bin', pluginId: 'whisperer',
        PluginService: { loadPluginData: () => 'http://server:8910' },
        Proc: { runCommand(id, command, callback) { pending.push({ command, callback }); } },
    });
    vm.runInContext(settings.match(/^    function serverLoadModel\([^]*?^    }/m)[0], c);
    c.serverLoadModel({ name: 'model' });
    const command = pending[0].command;
    assert.equal(command[0], 'curl');
    assert.equal(command[4], '--form-string');
    assert.equal(command[5], 'model=/models/a;type=text & b.bin');
    assert.equal(command[6], 'http://server:8910/load');
    assert.doesNotMatch(command.join(' '), /systemctl|sed|\.service/);
});

test('AI local fallback rechecks readiness while preserving the take', () => {
    const { context: c, pending } = harness();
    c.sessionDir = '/runtime/whisperer.take';
    c.sttState = 'aiError';
    c.localReady = false;
    c.fallbackToLocal();
    assert.equal(c.sessionDir, '/runtime/whisperer.take');
    assert.equal(c.transcriber.running, false);
    pending.shift().callback('/found/whisper-cli\n', 0);
    assert.equal(c.transcriber.running, true);
});

test('recorder creates mode-0600 audio even with a permissive parent umask', () => {
    const runtime = mkdtempSync(join(tmpdir(), "whisperer-record 'quoted-"));
    try {
        writeFileSync(join(runtime, 'pw-record'), '#!/bin/sh\nfor last do :; done\nprintf audio > "$last"\n', { mode: 0o755 });
        const { context: c } = harness();
        c.aecActive = false;
        c.recordingPath = join(runtime, 'recording.wav');
        const body = source.match(/id: recorder[^]*?        command: {\n([^]*?)^        }/m)[1];
        const command = vm.runInContext(`(function() {${body}})()`, c);
        const oldMask = process.umask(0);
        let result;
        try { result = run(command, { PATH: `${runtime}:${process.env.PATH}` }); }
        finally { process.umask(oldMask); }
        assert.equal(result.status, 0, result.stderr);
        assert.equal(statSync(c.recordingPath).mode & 0o777, 0o600);
    } finally { rmSync(runtime, { recursive: true, force: true }); }
});

test('switching backends in flight does not change transcript parsing or failure reporting', () => {
    for (const [launched, next, out, expected] of [
        ['parakeet', 'whisper.cpp', 'log line\n{"text":"Hello there."}\n', 'Hello there.'],
        ['parakeet-server', 'whisper.cpp', '{"text":"Hello there."}', 'Hello there.'],
        ['whisper.cpp', 'parakeet', '{"text":"literal"}', '{"text":"literal"}'],
    ]) {
        const { context: c } = harness();
        c.backend = launched;
        c.startLocalTranscription(launched);
        c.backend = next;
        c.finishLocalTranscription(c.transcriber.launchedBackend, 0, out, '');
        assert.equal(c.doneText, expected);
        c.finishLocalTranscription(c.transcriber.launchedBackend, 1, '', 'details\nconnection lost\n');
        assert.equal(c.doneText, `${launched} failed (code 1): connection lost`);
    }
});

test('Parakeet rejects diagnostics and malformed responses without delivering them', () => {
    for (const backend of ['parakeet', 'parakeet-server']) {
        for (const out of ['not JSON', '{"error":"failed"}', '{"text":42}']) {
            const { context: c } = harness();
            let deliveries = 0;
            c.pushHistory = () => { deliveries++; };
            c.finishLocalTranscription(backend, 0, out, '');
            assert.equal(c.sttState, 'error');
            assert.equal(c.doneText, `${backend} returned an invalid transcript`);
            assert.equal(deliveries, 0);
        }
        const { context: c } = harness();
        c.finishLocalTranscription(backend, 0, '{"text":""}', '');
        assert.equal(c.doneText, 'No speech detected');
    }
});

test('local Parakeet formatting options are independent and off by default', () => {
    const input = 'Um, well, the value is, uh, thirteen point zero, not 13.00.';
    for (const [removeHesitations, formatNumbers, expected] of [
        [false, false, input],
        [true, false, 'Well, the value is thirteen point zero, not 13.00.'],
        [false, true, 'Um, well, the value is, uh, 13.0, not 13.00.'],
        [true, true, 'Well, the value is 13.0, not 13.00.'],
    ]) {
        for (const backend of ['parakeet', 'parakeet-server']) {
            const { context: c } = harness();
            c.parakeetRemoveHesitations = removeHesitations;
            c.parakeetFormatEnglishNumbers = formatNumbers;
            c.finishLocalTranscription(backend, 0, JSON.stringify({ text: input }), '');
            assert.equal(c.doneText, expected);
        }
    }
    const { context: c } = harness();
    c.parakeetRemoveHesitations = c.parakeetFormatEnglishNumbers = true;
    c.backend = 'parakeet';
    c.finishLocalTranscription('whisper.cpp', 0, input, '');
    assert.equal(c.doneText, input);
});

test('hesitation filtering preserves words and skips filler-only takes', () => {
    const { context: c } = harness();
    c.parakeetRemoveHesitations = true;
    c.finishLocalTranscription('parakeet', 0, '{"text":"Um, uh, (ehm)."}', '');
    assert.equal(c.doneText, 'No speech detected');
    c.finishLocalTranscription('parakeet', 0, '{"text":"We (uh) like hummus, well enough."}', '');
    assert.equal(c.doneText, 'We like hummus, well enough.');
});

test('English formatting handles grouped cardinals and fractional zeros without rewriting identifiers', () => {
    const { context: c } = harness();
    c.parakeetFormatEnglishNumbers = true;
    for (const [text, expected] of [
        ['We counted one thousand two hundred and forty-five.', 'We counted 1245.'],
        ['Use 13 point oh five zero or thirteen point eighteen.', 'Use 13.050 or 13.18.'],
        ['One-to-one, version 13.0, and point to chapter twenty-one.', 'One-to-one, version 13.0, and point to chapter 21.'],
        ['Point zero at éone and one_two.', 'Point 0 at éone and one_two.'],
    ]) {
        c.finishLocalTranscription('parakeet-server', 0, JSON.stringify({ text }), '');
        assert.equal(c.doneText, expected);
    }
});

test('Parakeet shows transcribing even when translation is enabled for AI', () => {
    const { context: c } = harness();
    Object.assign(c, { sttState: 'transcribing', translateToEnglish: true });
    for (const backend of ['parakeet', 'parakeet-server']) {
        c.backend = backend;
        assert.equal(c.stateLabel(), 'Transcribing (parakeet-tdt-0.6b-v3)…');
    }
    c.sessionBackend = 'whisper.cpp';
    assert.equal(c.stateLabel(), 'Translating (model)…');
});

test('Parakeet cleanup matches spoken snippet triggers without formatting expansions', () => {
    const { context: c } = harness();
    c.parakeetRemoveHesitations = c.parakeetFormatEnglishNumbers = true;
    c.snippets = [{ trigger: 'three cheers', text: 'Three cheers!\\nHip hip hooray!' }];
    c.finishLocalTranscription('parakeet', 0, '{"text":"Um, three cheers."}', '');
    assert.equal(c.doneText, 'Three cheers!\nHip hip hooray!');
});

test('parakeet CLI command passes model files, threads, and safe hotwords file', () => {
    const runtime = mkdtempSync(join(tmpdir(), "whisperer-pk-cli 'quoted-"));
    try {
        const modelDir = '/model dir';
        writeFileSync(join(runtime, 'sherpa-onnx-offline'), `#!/usr/bin/env python3
import json, os, sys
args = sys.argv[1:]
hot = next(a for a in args if a.startswith('--hotwords-file='))
path = hot.split('=', 1)[1]
with open(path) as f:
    content = f.read()
print(json.dumps({"text": content.strip().replace("\\n", "|") + " @ " + str(len(args))}))
`, { mode: 0o755 });
        const { context: c } = harness();
        const words = ["Quark", "a 'b; $(touch pwned)"];
        Object.assign(c, {
            backend: 'parakeet', sessionDir: runtime, parakeetModelDir: modelDir,
            recordingPath: join(runtime, 'recording.wav'), transcribeThreads: 8,
            vocabWords: () => words,
        });
        const result = run(c.parakeetCommand(), { PATH: `${runtime}:${process.env.PATH}` });
        assert.equal(result.status, 0, result.stderr);
        assert.equal(result.stdout.trim(), '{"text": "Quark|a \'b; $(touch pwned) @ 13"}');
        assert.equal(existsSync(join(runtime, 'pwned')), false);
        const cmd = c.parakeetCommand();
        // No custom words: no hotwords file, no shell wrapper, just the CLI.
        c.vocabWords = () => [];
        const plain = c.parakeetCommand();
        assert.equal(plain[0], 'sherpa-onnx-offline');
        assert.ok(plain.includes('--encoder=' + modelDir + '/encoder.int8.onnx'));
        assert.ok(plain.includes('--num-threads=8'));
        assert.equal(plain.at(-1), join(runtime, 'recording.wav'));
        assert.equal(cmd[0], 'sh');
    } finally { rmSync(runtime, { recursive: true, force: true }); }
});

test('parakeet-server command invokes the bundled client with URL and WAV', () => {
    const { context: c } = harness();
    c.recordingPath = '/runtime/rec.wav';
    assert.deepEqual(Array.from(c.parakeetServerCommand()), [
        'python3', '/plugin/scripts/sherpa-ws-client.py', 'ws://127.0.0.1:6006', '/runtime/rec.wav',
    ]);
    c.parakeetServerFallback = true;
    const command = c.parakeetServerCommand();
    assert.deepEqual(Array.from(command.slice(0, 3)), ['timeout', '--kill-after=2s', '60s']);
    const result = run([command[0], command[1], '0.1s', 'sleep', '2']);
    assert.equal(result.status, 124, result.stderr);
});

test('Parakeet CLI preflight and recording both require bpe.vocab', () => {
    const runtime = mkdtempSync(join(tmpdir(), "whisperer-pk-ready 'quoted-"));
    try {
        const { context: c, pending } = harness();
        c.detectBackends = () => {};
        c.backend = 'parakeet';
        c.parakeetModelDir = join(runtime, 'model');
        mkdirSync(c.parakeetModelDir);
        writeFileSync(join(runtime, 'sherpa-onnx-offline'), '#!/bin/sh\nexit 0\n', { mode: 0o755 });
        for (const file of ['encoder.int8.onnx', 'decoder.int8.onnx', 'joiner.int8.onnx', 'tokens.txt'])
            writeFileSync(join(c.parakeetModelDir, file), 'fixture');

        c.checkPreflight();
        const preflight = pending.find(p => p.id.startsWith('whisperer.preflight.pkmodel.'));
        c.probeBackend(c.backend, ready => { c.ready = ready; });
        const recording = pending.at(-1);
        const env = { PATH: `${runtime}:${process.env.PATH}` };
        for (const present of [false, true]) {
            if (present)
                writeFileSync(join(c.parakeetModelDir, 'bpe.vocab'), 'fixture');
            for (const probe of [preflight, recording]) {
                const { stdout, status } = run(probe.command, env);
                probe.callback(stdout, status);
            }
            assert.equal(c.parakeetModelReady, present);
            assert.equal(c.ready, present);
        }
    } finally { rmSync(runtime, { recursive: true, force: true }); }
});

test('Parakeet server readiness probes the configured WebSocket endpoint', () => {
    const { context: c, pending } = harness();
    c.backend = 'parakeet-server';
    c.parakeetServerUrl = 'ws://127.0.0.1:6007';
    c.probeBackend(c.backend, ok => { c.ready = ok; });
    const { command, callback } = pending.shift();
    assert.deepEqual(Array.from(command), [
        'python3', '/plugin/scripts/sherpa-ws-client.py', '--probe', 'ws://127.0.0.1:6007',
    ]);
    callback('', 1);
    assert.equal(c.ready, false);
    callback('', 0);
    assert.equal(c.ready, true);
});

test('offline Parakeet uses the local model for one take and tries the server again on the next', () => {
    const { context: c, pending } = harness();
    Object.assign(c, { backend: 'parakeet-server', parakeetServerFallback: true,
        duckMarkerPath: '/runtime/whisperer.take/ducked' });

    for (const online of [false, true]) {
        c.startRecording(false);
        const probe = pending.shift();
        assert.equal(probe.command[0], 'python3');
        probe.callback('', online ? 0 : 1);
        if (!online) {
            assert.equal(c.sttState, 'preparing');
            const local = pending.shift();
            assert.equal(local.command.at(-1), c.modelPath);
            local.callback('/found/whisper-cli\n', 0);
        }
        pending.shift().callback('/runtime/whisperer.take\n', 0);
        assert.equal(c.sttState, 'recording');
        assert.equal(c.sessionBackend, online ? 'parakeet-server' : 'whisper.cpp');
        assert.equal(c.backend, 'parakeet-server');
        assert.equal(pending.length, 0);
        c.cancelRecording();
    }
});

test('server fallback never opens the mic if disabled or the Whisper.cpp model is missing', () => {
    for (const enabled of [false, true]) {
        const { context: c, pending } = harness();
        Object.assign(c, { backend: 'parakeet-server', parakeetServerFallback: enabled, checkPreflight() {} });
        c.startRecording(false);
        pending.shift().callback('', 1);
        if (enabled)
            pending.shift().callback('', 1);
        assert.equal(c.sttState, 'error');
        assert.equal(c.sessionDir, '');
        assert.equal(c.recorder.running, false);
        assert.equal(pending.length, 0);
    }
});

test('late server or Whisper.cpp probe cannot restart cancelled preparation', () => {
    for (const waitingOnFallback of [false, true]) {
        const { context: c, pending } = harness();
        Object.assign(c, { backend: 'parakeet-server', parakeetServerFallback: true });
        c.startRecording(false);
        if (waitingOnFallback)
            pending.shift().callback('', 1);
        c.cancelRecording();
        pending.shift().callback('/stale/whisper-cli\n', waitingOnFallback ? 0 : 1);
        assert.equal(pending.length, 0);
        assert.equal(c.sttState, 'idle');
        assert.equal(c.sessionDir, '');
        assert.equal(c.whisperBin, '/missing/bin');
    }
});

test('a disconnect, timeout, or malformed server response retries the original WAV once', () => {
    const runtime = mkdtempSync(join(tmpdir(), 'whisperer-pk-fallback-'));
    try {
        const wav = join(runtime, 'recording.wav');
        const binary = join(runtime, 'whisper-cli');
        writeFileSync(wav, 'Original audio fixture.');
        writeFileSync(binary, '#!/bin/sh\nwhile [ "$#" -gt 1 ]; do\n  if [ "$1" = -f ]; then exec cat "$2"; fi\n  shift\ndone\nexit 2\n', { mode: 0o755 });
        for (const [status, response, error] of [[1, '', 'connection closed'], [124, '', ''], [0, '{}', '']]) {
            const { context: c, pending, detached } = harness();
            const typed = [];
            Object.assign(c, {
                backend: 'parakeet-server', parakeetServerFallback: true, sessionDir: runtime,
                recordingPath: wav, sttState: 'transcribing', vocabPrompt: '',
                language: 'en', transcribeThreads: 4, pushHistory: text => typed.push(text),
            });
            c.startLocalTranscription('parakeet-server');
            c.transcriber.running = false;
            c.finishLocalTranscription('parakeet-server', status, response, error);
            assert.equal(detached.length, 0);
            assert.deepEqual(typed, []);
            pending.shift().callback(binary + '\n', 0);
            assert.equal(c.transcriber.launchedBackend, 'whisper.cpp');
            assert.equal(c.transcriber.running, true);
            assert.equal(c.stateLabel(), 'Transcribing (model)…');
            const result = run(c.whisperCppCommand());
            assert.equal(result.status, 0, result.stderr);
            c.finishLocalTranscription('whisper.cpp', result.status, result.stdout, result.stderr);
            assert.deepEqual(typed, ['Original audio fixture.']);
            assert.equal(pending.length, 0);
            assert.equal(detached.at(-1).at(-1), runtime);
            assert.equal(c.backend, 'parakeet-server');
        }
    } finally { rmSync(runtime, { recursive: true, force: true }); }
});

test('a successful server response, including empty speech, does not try Whisper.cpp', () => {
    for (const text of ['Remote transcript.', '']) {
        const { context: c, pending } = harness();
        Object.assign(c, { backend: 'parakeet-server', parakeetServerFallback: true,
            sessionDir: '/runtime/whisperer.take', sttState: 'transcribing' });
        c.finishLocalTranscription('parakeet-server', 0, JSON.stringify({ text }), '');
        assert.equal(c.doneText, text || 'No speech detected');
        assert.equal(c.sessionDir, '');
        assert.equal(pending.length, 0);
    }
});

test('a missing or failed Whisper.cpp retry ends the take without further probes', () => {
    for (const ready of [false, true]) {
        const { context: c, pending, detached } = harness();
        Object.assign(c, { backend: 'parakeet-server', sttState: 'transcribing', parakeetServerFallback: true,
            sessionDir: '/runtime/whisperer.take' });
        c.finishLocalTranscription('parakeet-server', 1, '', 'connection closed');
        pending.shift().callback('/found/whisper-cli\n', ready ? 0 : 1);
        if (ready)
            c.finishLocalTranscription('whisper.cpp', 1, '', 'invalid model');
        assert.match(c.doneText, ready ? /whisper\.cpp failed.*invalid model/ : /connection closed.*fallback is unavailable/);
        assert.equal(c.sttState, 'error');
        assert.equal(pending.length, 0);
        assert.equal(detached.at(-1).at(-1), '/runtime/whisperer.take');
    }
});

test('AI “Use local” preserves the take and can resolve to Whisper.cpp with the server offline', () => {
    const { context: c, pending, detached } = harness();
    Object.assign(c, { backend: 'parakeet-server', parakeetServerFallback: true,
        sessionDir: '/runtime/whisperer.take', sttState: 'aiError' });
    c.fallbackToLocal();
    pending.shift().callback('', 1);
    pending.shift().callback('/found/whisper-cli\n', 0);
    assert.equal(c.transcriber.launchedBackend, 'whisper.cpp');
    assert.equal(c.sessionDir, '/runtime/whisperer.take');
    assert.equal(detached.length, 0);
});

test('faster-whisper output stays inside the take and is removed after reading', () => {
    const runtime = mkdtempSync(join(tmpdir(), "whisperer-cli 'quoted-"));
    try {
        writeFileSync(join(runtime, 'whisper-ctranslate2'), `#!/bin/sh
while [ "$#" -gt 0 ]; do
    if [ "$1" = --output_dir ]; then shift; printf 'test transcript' > "$1/recording.txt"; exit 0; fi
    shift
done
exit 1
`, { mode: 0o755 });
        const { context: c } = harness();
        Object.assign(c, { sessionDir: runtime, recordingPath: join(runtime, 'recording.wav'),
            translateToEnglish: false, transcribeThreads: 4, language: 'en', vocabPrompt: '' });
        const result = run(c.fasterWhisperCommand(), { PATH: `${runtime}:${process.env.PATH}` });
        assert.equal(result.status, 0, result.stderr);
        assert.equal(result.stdout, 'test transcript');
        assert.equal(existsSync(join(runtime, 'cli-out')), false);
    } finally { rmSync(runtime, { recursive: true, force: true }); }
});

test('cleanup waits for media ducking and restores players before deleting the marker', async () => {
    const runtime = mkdtempSync(join(tmpdir(), "whisperer-media 'quoted-"));
    const take = join(runtime, 'take');
    // Keep the fake playerctl outside the directory cleanup removes.
    const { mkdirSync } = await import('node:fs');
    mkdirSync(take, { mode: 0o700 });
    try {
        writeFileSync(join(runtime, 'playerctl'), `#!/bin/sh
case "$1" in
    -l) printf 'player\\n';;
    -p) case "$3" in
        status) printf ready > "$TEST_RUNTIME/ready"; sleep 0.1; printf Playing;;
        pause|play) printf '%s\\n' "$3" >> "$TEST_RUNTIME/events";;
    esac;;
esac
`, { mode: 0o755 });
        const { context: c, detached } = harness();
        Object.assign(c, { sessionDir: take, duckMarkerPath: join(take, 'ducked'),
            cancelBackgroundMusic: true, aecTier: 'duck' });
        const env = { ...process.env, PATH: `${runtime}:${process.env.PATH}`, TEST_RUNTIME: runtime };
        c.duckMedia();
        const command = detached.shift();
        const child = spawn(command[0], Array.from(command.slice(1)), { env });
        const ended = once(child, 'exit');
        // Wait until ducking holds the lock, then race cleanup against its pause.
        const deadline = Date.now() + 2000;
        while (!existsSync(join(runtime, 'ready')) && Date.now() < deadline)
            await new Promise(resolve => setTimeout(resolve, 5));
        assert.equal(existsSync(join(runtime, 'ready')), true);
        c.cleanupSession();
        const cleanup = detached.shift();
        assert.equal(run(cleanup, env).status, 0);
        await ended;
        assert.equal(readFileSync(join(runtime, 'events'), 'utf8'), 'pause\nplay\n');
        assert.equal(existsSync(take), false);
    } finally { rmSync(runtime, { recursive: true, force: true }); }
});

test('late AEC probe callbacks do nothing after widget teardown', () => {
    for (const destroyed of [false, true]) {
        const { context: c, pending } = harness();
        Object.assign(c, { cancelBackgroundMusic: true, aecTier: 'aec', aecReady: false,
            aecSourceName: 'whisperer-aec' });
        let called = false;
        c.ensureAecModule(() => { called = true; });
        if (destroyed) c.root = null;
        else c.shuttingDown = true;
        assert.doesNotThrow(() => pending.shift().callback('', 0));
        assert.equal(c.aecReady, false);
        assert.equal(called, false);
    }
});

test('a take directory created after widget destruction is still removed', () => {
    const directory = mkdtempSync(join(tmpdir(), 'whisperer-late-session-'));
    try {
        const { context: c, pending, detached } = harness();
        c.startRecording(true);
        c.root = null;
        assert.doesNotThrow(() => pending.shift().callback(directory + '\n', 0));
        assert.equal(c.sessionDir, '');
        assert.equal(run(detached.shift()).status, 0);
        assert.equal(existsSync(directory), false);
    } finally { rmSync(directory, { recursive: true, force: true }); }
});

function meterFixture() {
    const pcm = Buffer.alloc(4800);
    for (let i = 800; i < 1600; i++) pcm.writeInt16LE(i % 2 ? -1234 : 1234, i * 2);
    for (let i = 1600; i < 2400; i++) pcm.writeInt16LE(-32768, i * 2);
    return pcm;
}

for (const capability of ['raw', 'legacy', 'help-fails']) {
    for (const aecActive of [false, true]) {
        test(`level meter decodes exact peaks with ${capability}, AEC=${aecActive}`, async () => {
            const runtime = mkdtempSync(join(tmpdir(), "whisperer-meter 'quoted-"));
            try {
                const pcm = meterFixture();
                const { endianness } = await import('node:os');
                if (endianness() === 'BE') pcm.swap16();
                writeFileSync(join(runtime, 'pcm'), pcm);
                writeFileSync(join(runtime, 'pw-record'), `#!/usr/bin/env node
const fs = require('node:fs');
const args = process.argv.slice(2);
if (args.includes('--help')) {
    console.log(process.env.METER_CAPABILITY === 'raw' ? '  -a, --raw RAW mode' : '  --format Sample format');
    process.exit(process.env.METER_CAPABILITY === 'help-fails' ? 1 : 0);
}
fs.writeFileSync(process.env.METER_RUNTIME + '/args', JSON.stringify(args));
const raw = process.env.METER_CAPABILITY === 'raw';
if (args.includes('--raw') !== raw || args.at(-1) !== (raw ? '-' : process.env.METER_RUNTIME + '/level-meter.raw')) process.exit(2);
const pcm = fs.readFileSync(process.env.METER_RUNTIME + '/pcm');
if (raw) process.stdout.write(pcm);
else fs.writeFileSync(args.at(-1), pcm);
`, { mode: 0o755 });
                const { context: c } = harness();
                // Pass even shell metacharacters literally rather than interpolating.
                Object.assign(c, { sessionDir: runtime, aecActive, aecSourceName: "aec ' source; $(false)" });
                const result = run(c.levelMonitorCommand(), {
                    PATH: `${runtime}:${process.env.PATH}`, METER_RUNTIME: runtime, METER_CAPABILITY: capability,
                });
                assert.equal(result.status, 0, result.stderr);
                assert.equal(result.stderr, '');
                assert.equal(result.stdout, '0\n1234\n32768\n');
                const args = JSON.parse(readFileSync(join(runtime, 'args'), 'utf8'));
                assert.equal(args.includes('--target'), aecActive);
                if (aecActive) assert.equal(args[args.indexOf('--target') + 1], c.aecSourceName);
            } finally { rmSync(runtime, { recursive: true, force: true }); }
        });
    }
}
