[package]
name = "preact"
edition = "v0.13.3"
version = "0.1.0"

[dependencies]
ael = { path = ".gen/ael" }
packs = { path = ".gen/packs" }

[ael]
ignore = ["compat/src/index.d.ts", "compat/src/internal.d.ts", "compat/src/suspense-list.d.ts", "compat/src/suspense.d.ts", "debug/src/internal.d.ts", "hooks/src/index.d.ts", "hooks/src/internal.d.ts", "src/index.d.ts", "src/internal.d.ts", "src/jsx.d.ts", "test-utils/src/index.d.ts"]
