all:
	dune build @install @runtest

fmt:
	dune build @fmt --auto-promote

# Run separately from the OCaml runtime so LeakSanitizer sees worker exits.
test-dbn-pool:
	mkdir -p _build
	$(CC) -std=c11 -g -O2 -pthread -fsanitize=address,undefined -Isrc \
		test/test_dbn_pool.c src/jsondec_dbn.c -lyyjson -o _build/test_dbn_pool
	ASAN_OPTIONS=detect_leaks=1 _build/test_dbn_pool

clean:
	dune clean

.PHONY: all fmt test-dbn-pool clean
