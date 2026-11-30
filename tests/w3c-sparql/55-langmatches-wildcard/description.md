# 55-langmatches-wildcard

W3C SPARQL 1.1 §17.4.3.2: `langMatches(tag, "*")`. The range `"*"`
matches any non-empty language tag, so every language-tagged title
matches and the untagged one, whose `lang` is `""`, does not.

The data is the same as in `54-langmatches-range`.

Hand-computed expected output (byte-sorted):

```jsonl
{"t": "Color"}
{"t": "Colour"}
{"t": "Colour"}
{"t": "Couleur"}
{"t": "Farbe"}
{"t": "Kolor"}
```

Issue #194: before it, the FILTER was refused as not translatable.
