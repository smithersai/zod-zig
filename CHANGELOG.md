# Changelog

## Unreleased

- Select object schemas by a required string tag and preserve errors inside the chosen object.
- Allow per-string UTF-16 length bounds for JavaScript adapters. Existing schemas still count code points.
- Add the JSON schema reader, parsed object output, defaults and typed issue paths.
- Compare native behavior with Zod 4.6.7 and exercise allocation failures.
