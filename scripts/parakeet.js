// Preflight, cache scans and installation all require the same readable files.
// Pass the model directory as an argument, never as part of the shell source.
var modelCheck = 'valid_model() { ' +
    'for f in encoder.int8.onnx decoder.int8.onnx joiner.int8.onnx tokens.txt bpe.vocab; do ' +
    '[ -f "$1/$f" ] && [ -r "$1/$f" ] || return 1; done; }; '
