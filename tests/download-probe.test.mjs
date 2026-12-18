// Run with: node --test tests/download-probe.test.mjs
// Verify that progress polling and cancel cleanup never match their own argv.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'node:child_process';
import { once } from 'node:events';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import vm from 'node:vm';

const source = readFileSync(new URL('../WhispererSettings.qml', import.meta.url), 'utf8');
const Parakeet = vm.createContext();
vm.runInContext(readFileSync(new URL('../scripts/parakeet.js', import.meta.url), 'utf8'), Parakeet);

function extractFn(name) {
    const re = new RegExp(`^    function ${name}\\([^]*?^    }`, 'm');
    const match = source.match(re);
    assert.ok(match, `missing QML function ${name}`);
    return match[0];
}

function makeHarness(tmpDir) {
    const commands = [];
    const context = vm.createContext({
        modelsDir: join(tmpDir, 'models'),
        fwDir: join(tmpDir, 'faster-whisper'),
        pkDir: join(tmpDir, 'parakeet'),
        pkReleaseBase: '',
        Parakeet,
        cancelling: {},
        fwCancelling: {},
        pkCancelling: {},
        downloadPercent: { 'medium.en': 50 },
        fwDownloadPercent: { 'medium.en': 50 },
        pkDownloadPercent: {},
        downloadError: '',
        Proc: {
            runCommand: (_id, argv, cb) => {
                commands.push({ argv, cb });
            },
        },
        refresh: () => {},
        fwRefresh: () => {},
        pkRefresh: () => {},
    });
    for (const fn of ['modelFile', 'modelFullPath', 'downloadProbe', 'cancelDownload', 'formatDownloadError', 'fwModelDir', 'fwProbe', 'fwCancel', 'pkModelDir', 'pkProbe', 'pkCancel', 'pkDownload']) {
        vm.runInContext(extractFn(fn), context);
    }
    return { context, commands };
}

test('whisper.cpp progress probe does not self-match its own shell', () => {
    const tmpDir = mkdtempSync(join(tmpdir(), 'whisperer-probe-'));
    try {
        const { context } = makeHarness(tmpDir);
        mkdirSync(context.modelsDir, { recursive: true });
        const basePath = context.modelFullPath('medium.en');
        const partPath = basePath + '.part';
        writeFileSync(partPath, '1234567890');

        const probe = context.downloadProbe('medium.en');
        const out = execFileSync('sh', [
            '-c',
            'stat -c %s "$1.part" 2>/dev/null || echo 0; pgrep -fc "$2" 2>/dev/null || echo 0',
            '_',
            basePath,
            probe,
        ], { encoding: 'utf8' });

        const [size, alive] = out.trim().split('\n').map(Number);
        assert.equal(size, 10);
        assert.equal(alive, 0, 'pgrep -fc self-matched the polling shell');
    } finally {
        rmSync(tmpDir, { recursive: true, force: true });
    }
});

test('whisper.cpp cancelDownload removes .part without killing its own shell', () => {
    const tmpDir = mkdtempSync(join(tmpdir(), 'whisperer-cancel-'));
    try {
        const { context, commands } = makeHarness(tmpDir);
        mkdirSync(context.modelsDir, { recursive: true });
        const partPath = context.modelFullPath('medium.en') + '.part';
        writeFileSync(partPath, 'partial');

        context.cancelDownload({ name: 'medium.en' });
        assert.equal(commands.length, 1);
        const [bin, ...args] = commands[0].argv;
        execFileSync(bin, args);

        assert.equal(existsSync(partPath), false, '.part file should be deleted by cancelDownload');
    } finally {
        rmSync(tmpDir, { recursive: true, force: true });
    }
});

test('faster-whisper progress probe does not self-match its own shell', () => {
    const tmpDir = mkdtempSync(join(tmpdir(), 'whisperer-fw-probe-'));
    try {
        const { context } = makeHarness(tmpDir);
        const modelDir = context.fwModelDir('medium.en');
        const partDir = modelDir + '.part';
        mkdirSync(partDir, { recursive: true });
        writeFileSync(join(partDir, 'model.bin'), 'abcdef');

        const probe = context.fwProbe('medium.en');
        const out = execFileSync('sh', [
            '-c',
            'stat -c %s "$1.part/model.bin" 2>/dev/null || echo 0; pgrep -fc "$2" 2>/dev/null || echo 0',
            '_',
            modelDir,
            probe,
        ], { encoding: 'utf8' });

        const [size, alive] = out.trim().split('\n').map(Number);
        assert.equal(size, 6);
        assert.equal(alive, 0, 'pgrep -fc self-matched the faster-whisper polling shell');
    } finally {
        rmSync(tmpDir, { recursive: true, force: true });
    }
});

test('faster-whisper fwCancel removes .part dir without killing its own shell', () => {
    const tmpDir = mkdtempSync(join(tmpdir(), 'whisperer-fw-cancel-'));
    try {
        const { context, commands } = makeHarness(tmpDir);
        const partDir = context.fwModelDir('medium.en') + '.part';
        mkdirSync(partDir, { recursive: true });
        writeFileSync(join(partDir, 'model.bin'), 'partial');

        context.fwCancel({ name: 'medium.en' });
        assert.equal(commands.length, 1);
        const [bin, ...args] = commands[0].argv;
        execFileSync(bin, args);

        assert.equal(existsSync(partDir), false, '.part directory should be deleted by fwCancel');
    } finally {
        rmSync(tmpDir, { recursive: true, force: true });
    }
});

test('parakeet progress probe does not self-match its own shell', () => {
    const tmpDir = mkdtempSync(join(tmpdir(), 'whisperer-pk-probe-'));
    try {
        const { context } = makeHarness(tmpDir);
        const modelDir = context.pkModelDir('parakeet-tdt-0.6b-v3');
        const partDir = modelDir + '.part';
        mkdirSync(partDir, { recursive: true });
        writeFileSync(join(partDir, 'model.tar.bz2'), 'abcdef');

        const probe = context.pkProbe('parakeet-tdt-0.6b-v3');
        const out = execFileSync('sh', [
            '-c',
            'stat -c %s "$1.part/model.tar.bz2" 2>/dev/null || echo 0; pgrep -fc "$2" 2>/dev/null || echo 0',
            '_',
            modelDir,
            probe,
        ], { encoding: 'utf8' });

        const [size, alive] = out.trim().split('\n').map(Number);
        assert.equal(size, 6);
        assert.equal(alive, 0, 'pgrep -fc self-matched the parakeet polling shell');
    } finally {
        rmSync(tmpDir, { recursive: true, force: true });
    }
});

test('Parakeet progress and cancellation isolate two downloads of the same model', { timeout: 5000 }, async () => {
    const tmpDir = mkdtempSync(join(tmpdir(), "whisperer-pk [cache]+ '"));
    const children = [];
    async function download(path) {
        mkdirSync(path, { recursive: true });
        const child = spawn(process.execPath, ['-e', 'setInterval(() => {}, 1000)', path + '/model.tar.bz2']);
        const exit = once(child, 'exit');
        children.push({ child, exit });
        await once(child, 'spawn');
        return { child, exit };
    }
    try {
        const { context, commands } = makeHarness(tmpDir);
        const name = 'parakeet-tdt-0.6b-v3';
        const partDir = context.pkModelDir(name) + '.part';
        const otherDir = join(tmpDir, 'other', 'parakeet', name + '.part');
        const target = await download(partDir);
        const other = await download(otherDir);

        const matches = execFileSync('pgrep', ['-f', context.pkProbe(name)], { encoding: 'utf8' });
        assert.deepEqual(matches.trim().split('\n').map(Number), [target.child.pid]);

        context.pkCancel({ name });
        const [bin, ...args] = commands[0].argv;
        execFileSync(bin, args);

        assert.deepEqual(await target.exit, [null, 'SIGTERM']);
        assert.equal(existsSync(partDir), false);
        assert.equal(existsSync(otherDir), true);
        process.kill(other.child.pid, 0);
    } finally {
        for (const { child } of children)
            child.kill();
        await Promise.all(children.map(({ exit }) => exit));
        rmSync(tmpDir, { recursive: true, force: true });
    }
});

test('Parakeet cache scan ignores incomplete models and extracted .part directories', () => {
    const tmpDir = mkdtempSync(join(tmpdir(), 'whisperer-pk-scan-'));
    try {
        const { context: c, commands } = makeHarness(tmpDir);
        Object.assign(c, {
            pluginId: 'whisperer',
            PluginService: { loadPluginData: (_id, _key, fallback) => fallback },
            pkCatalog: [{ name: 'pending' }],
        });
        vm.runInContext(extractFn('pkRefresh'), c);
        for (const name of ['complete', 'incomplete', 'pending.part']) {
            const dir = c.pkModelDir(name);
            mkdirSync(dir, { recursive: true });
            for (const f of ['encoder.int8.onnx', 'decoder.int8.onnx', 'joiner.int8.onnx', 'tokens.txt'])
                writeFileSync(join(dir, f), 'fixture');
            if (name !== 'incomplete')
                writeFileSync(join(dir, 'bpe.vocab'), 'fixture');
        }
        c.pkRefresh();
        const { argv: [bin, ...args], cb } = commands[0];
        cb(execFileSync(bin, args, { encoding: 'utf8' }), 0);
        assert.deepEqual(Array.from(c.pkInstalled), ['complete']);
        assert.deepEqual(Object.keys(c.pkDownloadPercent), ['pending']);
    } finally {
        rmSync(tmpDir, { recursive: true, force: true });
    }
});

test('parakeet download unpacks the release archive and verifies its bytes', () => {
    const tmpDir = mkdtempSync(join(tmpdir(), 'whisperer-pk-download-'));
    try {
        const { context, commands } = makeHarness(tmpDir);
        const archive = 'sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8';
        const src = join(tmpDir, 'src', archive);
        mkdirSync(src, { recursive: true });
        for (const f of ['encoder.int8.onnx', 'decoder.int8.onnx', 'joiner.int8.onnx', 'tokens.txt', 'bpe.vocab'])
            writeFileSync(join(src, f), f);
        const tarPath = join(tmpDir, archive + '.tar.bz2');
        execFileSync('tar', ['-cjf', tarPath, '-C', join(tmpDir, 'src'), archive]);
        const bytes = statSync(tarPath).size;
        context.pkReleaseBase = `file://${tmpDir}/`;
        context.pkDownload({ name: 'parakeet-tdt-0.6b-v3', archive, bytes });
        assert.equal(commands.length, 1);
        const [bin, ...args] = commands[0].argv;
        execFileSync(bin, args);
        const installed = context.pkModelDir('parakeet-tdt-0.6b-v3');
        for (const f of ['encoder.int8.onnx', 'decoder.int8.onnx', 'joiner.int8.onnx', 'tokens.txt', 'bpe.vocab'])
            assert.equal(existsSync(join(installed, f)), true, `${f} missing after unpack`);
        assert.equal(existsSync(installed + '.part'), false);
    } finally {
        rmSync(tmpDir, { recursive: true, force: true });
    }
});

test('parakeet download rejects a size mismatch and leaves no partial dir', () => {
    const tmpDir = mkdtempSync(join(tmpdir(), 'whisperer-pk-mismatch-'));
    try {
        const { context, commands } = makeHarness(tmpDir);
        const archive = 'fake-archive';
        const src = join(tmpDir, 'src', archive);
        mkdirSync(src, { recursive: true });
        for (const f of ['encoder.int8.onnx', 'decoder.int8.onnx', 'joiner.int8.onnx', 'tokens.txt', 'bpe.vocab'])
            writeFileSync(join(src, f), f);
        const tarPath = join(tmpDir, archive + '.tar.bz2');
        execFileSync('tar', ['-cjf', tarPath, '-C', join(tmpDir, 'src'), archive]);
        const bytes = statSync(tarPath).size + 1;
        context.pkReleaseBase = `file://${tmpDir}/`;
        context.pkDownload({ name: 'parakeet-tdt-0.6b-v3', archive, bytes });
        assert.equal(commands.length, 1);
        const [bin, ...args] = commands[0].argv;
        let status = 0;
        try {
            execFileSync(bin, args);
        } catch (e) {
            status = e.status;
        }
        assert.equal(status, 3);
        const installed = context.pkModelDir('parakeet-tdt-0.6b-v3');
        assert.equal(existsSync(installed), false);
        assert.equal(existsSync(installed + '.part'), false);
    } finally {
        rmSync(tmpDir, { recursive: true, force: true });
    }
});

test('formatDownloadError surfaces actual vs expected bytes on size mismatch', () => {
    const tmpDir = mkdtempSync(join(tmpdir(), 'whisperer-errmsg-'));
    try {
        const { context } = makeHarness(tmpDir);
        const msg = context.formatDownloadError('medium.en', 3, 'size-mismatch:1533774781:1528008539\n');
        assert.match(msg, /1533774781 bytes/);
        assert.match(msg, /expected 1528008539 bytes/);
        assert.match(msg, /upstream model file may have changed/);
    } finally {
        rmSync(tmpDir, { recursive: true, force: true });
    }
});
