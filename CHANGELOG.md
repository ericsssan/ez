# Changelog

## Unreleased

- Comment and README touch-ups from the #44 review: the README says how to build and run the JS unit tests from the repo root (#45).
- `EZ_SOURCE_TOO_LARGE` errors carry `neededBytes`, and a capped retry whose scratch block could not be reserved reports the size it measured instead of 0; `maxBufferBytes: Infinity` is documented as 2 GiB; a test checks the native failure codes without a stubbed binding (#43).
