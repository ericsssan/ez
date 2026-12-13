# Changelog

## Unreleased

- `EZ_SOURCE_TOO_LARGE` errors carry `neededBytes`, and a capped retry whose scratch block could not be reserved reports the size it measured instead of 0; `maxBufferBytes: Infinity` is documented as 2 GiB; a test checks the native failure codes without a stubbed binding (#43).
