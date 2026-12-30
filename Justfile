set shell := ["bash", "-c"]

default:
    @just --list

build:
    zig build

test:
    zig build test

[positional-arguments]
run *args:
    zig build run -- "$@"

fmt:
    zig fmt build.zig build.zig.zon src

lint:
    zig fmt --check build.zig build.zig.zon src

clean:
    rm -rf .zig-cache zig-out
