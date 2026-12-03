all:
	dune build @install @runtest

fmt:
	dune build @fmt --auto-promote

clean:
	dune clean

.PHONY: all fmt clean
