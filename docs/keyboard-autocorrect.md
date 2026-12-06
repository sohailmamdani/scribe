# Keyboard autocorrect

Build 71 expands the bundled English dictionary from 20,069 to 50,067 words
and the two-word context table from 236,859 to 242,338 pairs. This includes
ordinary vocabulary and inflections previously below the cutoff: dictation,
texting, reschedule, rescheduling, rebooting, multitasking, and synchronizing.

The engine combines this corpus with UIKit's `UITextChecker`, contact/shortcut
entries, touch positions, preceding-word context, and previously accepted or
rejected corrections. Dictionary search and ranking run off the main thread.
Typing is not sent to the online dictation service or any other server.

An Apple spelling suggestion missing from the corpus previously received a
frequency of 1, making it almost impossible to compete with older vocabulary.
It now receives a modest ranking prior of 5,000,000, below the 20,000,000 prior
for personal lexicon entries. These are ranking weights, not measured corpus
frequencies. Actual corpus frequencies remain unchanged. Existing confidence,
valid-word, personal-word, and language protections still apply.

The upstream contraction typo `you'v` is repaired to `you've`. A preferred
contraction now clears any other candidate's automatic-replacement flag, so
there is exactly one automatic choice.

## Rebuilding the data

Run `python3 scripts/build-autocorrect-dictionary.py`. The generator downloads
the MIT-licensed SymSpell data at a pinned commit, verifies both SHA-256
checksums, retains the top 50,000 words plus the upstream contraction
supplement, fixes the malformed contraction, and filters the bigrams to this
vocabulary. Two incidental tail entries in the old extraction (`rasbora` and
`inhibitive`) fall outside this cutoff and are no longer bundled. `--check` verifies reproducibility without changing files;
`--source-dir DIRECTORY` uses previously downloaded source files offline.
The attribution and license are in `ScribeKeyboard/AutocorrectData-LICENSE.txt`.

## Validation

Run `swift test` and `scripts/test-ios-keyboard.sh SIMULATOR_UDID`. The latter
uses the actual iOS spelling checker and production ranking engine with the
shipped dictionaries, plus the existing input-order, touch, contraction,
undo, capitalization, and host-field integration checks.

On the iOS 26.2 simulator, the previous and revised implementations produced:

| Input | Before | Build 71 |
| --- | --- | --- |
| `dictaton` | Automatically changed to dictator | Offers dictator/dictation; no automatic replacement |
| `backnd` | Automatically changed to backed | Offers backed/backend; no automatic replacement |
| `unmte` | Automatically changed to unite | Offers unmute first; no automatic replacement |
| `reshedule` | Suggestion only | Corrects to reschedule |
| `fronend` | Friend ranked first | Corrects to frontend |
| `walkthough` | Although ranked first | Corrects to walkthrough |
| `rebootng` | Reboot ranked first | Corrects to rebooting |
| `textng` | Text ranked first; texting absent | Offers texting first |

The expanded integration checks also protect 22 correctly spelled technical
and conversational words from automatic replacement. The 164 shared Swift
tests and the full keyboard integration harness passed.

A separate simulator probe loaded the actual bundled resources and ran 230
lookups. With the same revised engine, moving from the old to the new corpus
changed median lookup time from 3.0 to 3.3 ms, p95 from 5.0 to 7.2 ms, and
process physical footprint from 17.5 to 21.8 MiB. The 50k limit avoids the
extra resident indexes of the full 83k upstream dictionary. These are
simulator measurements, not physical-iPhone memory or typing benchmarks.

Ambiguous spellings still need a suggestion tap or stronger context. This is
an improvement to the existing English spelling engine, not Apple's full
predictive keyboard or a sentence-level language model.
