# 54-langmatches-range

W3C SPARQL 1.1 §17.4.3.2: `langMatches(tag, range)` with a language
range. This is RFC 4647 §3.3.1 basic filtering: the range matches a tag
that equals it, or that starts with it followed by `-`. The comparison
ignores case.

The range is `"EN"`, so the case is exercised on the range side.

| Title | Tag | Matches `"EN"` |
|---|---|---|
| Colour | `en-GB` | yes (prefix followed by `-`) |
| Color | `en-US` | yes |
| Colour | `en` | yes (equal) |
| Kolor | `eng` | no (`en` is followed by `g`, not `-`) |
| Farbe | `de` | no |
| Couleur | `fr` | no |
| Untagged | (none; `lang` is `""`) | no |

Hand-computed expected output (byte-sorted):

```jsonl
{"t": "Color"}
{"t": "Colour"}
{"t": "Colour"}
```

Issue #194: before it, the FILTER was refused as not translatable.
