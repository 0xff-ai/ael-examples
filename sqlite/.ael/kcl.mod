[package]
name = "sqlite"
edition = "v0.13.3"
version = "0.1.0"

[dependencies]
ael = { path = ".gen/ael" }
packs = { path = ".gen/packs" }

[ael]
# autosetup/ is the vendored autosetup + Jim Tcl (jimsh0.c) configure system, not SQLite source.
ignore = ["autosetup/**"]
