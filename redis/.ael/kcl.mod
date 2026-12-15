[package]
name = "redis"
edition = "v0.13.3"
version = "0.1.0"

[dependencies]
ael = { path = ".gen/ael" }
packs = { path = ".gen/packs" }

[ael]
ignore = [
    "deps/**",
    "src/release.h",
    "src/commands.def",
    "src/commands_with_reply_schema.def",
    "src/crc16_slottable.h",
    "modules/vector-sets/test.py",
]
