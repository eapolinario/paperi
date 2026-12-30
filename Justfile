set shell := ["bash", "-c"]

default:
    @just --list

build:
    zig build

test:
    zig build test

# Open an existing file in Paperi.
[positional-arguments]
run filepath:
    zig build run -- "$1"

fmt:
    zig fmt build.zig build.zig.zon src

lint:
    zig fmt --check build.zig build.zig.zon src

clean:
    rm -rf .zig-cache zig-out
