// Preflight, cache scans and installation all require the same readable files.
// Pass the model directory as an argument, never as part of the shell source.
var modelCheck = 'valid_model() { ' +
    'for f in encoder.int8.onnx decoder.int8.onnx joiner.int8.onnx tokens.txt bpe.vocab; do ' +
    '[ -f "$1/$f" ] && [ -r "$1/$f" ] || return 1; done; }; '

function removeHesitations(text) {
    // Match standalone sounds, not meaningful words like "like" or "well".
    const sound = "(?:u+h+m*|u+m+|e+h+m+|e+r+m+)"
    const hesitation = new RegExp("(^|,\\s*|\\s+)(?:\\(" + sound + "\\)|" + sound +
        ")(?=$|[\\s,.;:!?…])(?:\\s*,)?", "gi")
    let removedAtStart = false
    const cleaned = text.replace(hesitation, (match, prefix, offset) => {
        if (offset === 0 && !prefix)
            removedAtStart = true
        return ""
    }).trim()
    if (!removedAtStart)
        return cleaned
    return cleaned.replace(/^[.,!?;:…\s]+/, "").replace(/^./, c => c.toUpperCase())
}

var units = "zero one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen".split(" ")
var tens = "twenty thirty forty fifty sixty seventy eighty ninety".split(" ")
var scales = { thousand: 1000, million: 1000000, billion: 1000000000 }
var ones = units.slice(1, 10).join("|")
var pair = "(?:" + tens.join("|") + ")(?:[ -](?:" + ones + "))?|" + units.slice(1).join("|")
var group = "(?:(?:" + ones + ") hundred(?: (?:and )?(?:" + pair + "))?|" + pair + ")"
var cardinal = group + "(?: (?:thousand|million|billion)(?: (?:and )?" + group + ")?)*|zero"
var fractionalPiece = "[0-9]+|" + pair + "|zero|oh"
var fraction = new RegExp("\\b(?:" + fractionalPiece + ")\\b", "gi")
var number = new RegExp("\\b(?:(" + cardinal + "|[0-9]+) point ((?:" +
    fractionalPiece + ")(?: (?:" + fractionalPiece + "))*)|" + cardinal + ")\\b", "gi")

function cardinalValue(text) {
    if (/^[0-9]+$/.test(text))
        return text
    let total = 0
    let group = 0
    let previousScale = Infinity
    for (const word of text.toLowerCase().split(/[ -]/)) {
        if (word === "and")
            continue
        if (word === "hundred") {
            group *= 100
        } else if (scales[word]) {
            const scale = scales[word]
            if (scale >= previousScale || group === 0)
                return null
            total += group * scale
            group = 0
            previousScale = scale
        } else {
            const unit = units.indexOf(word)
            group += unit >= 0 ? unit : 20 + 10 * tens.indexOf(word)
        }
    }
    return String(total + group)
}

function isWordPart(ch) {
    // Don't rewrite pieces of hyphenated words, identifiers, or contractions.
    return !!ch && (ch.toLowerCase() !== ch.toUpperCase() || /[0-9_'’\-]/.test(ch))
}

function formatEnglishNumbers(text) {
    return text.replace(number, (match, whole, decimal, offset) => {
        if (isWordPart(text[offset - 1]) || isWordPart(text[offset + match.length]))
            return match
        const value = cardinalValue(whole || match)
        if (value === null)
            return match
        if (!decimal)
            return value
        // Assemble digits as strings so trailing zeros survive.
        return value + "." + decimal.match(fraction)
            .map(part => part.toLowerCase() === "oh" ? "0" : cardinalValue(part)).join("")
    })
}
