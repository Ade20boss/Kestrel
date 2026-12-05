CC = gcc
CFLAGS = -std=c11 -Wall -Wextra -pedantic -Wshadow -Wconversion -g -O1 -Iinclude
SRC = src/arena.c src/tensor.c src/dtype.c src/kestrel_topology.c

test: test_arena test_tensor test_dtype test_topology test_topology_oom test_topology_concurrent test_topology_growth test_topology_realloc_fail
	./test_tensor
	./test_arena
	./test_dtype
	./test_topology
	./test_topology_oom
	./test_topology_concurrent
	./test_topology_growth
	./test_topology_realloc_fail

test_arena: $(SRC) tests/test_arena.c
	$(CC) $(CFLAGS) $^ -o $@

test_tensor: $(SRC) tests/test_tensor.c
	$(CC) $(CFLAGS) $^ -o $@

test_dtype: $(SRC) tests/test_dtype.c
	$(CC) $(CFLAGS) $^ -o $@

test_topology: $(SRC) tests/test_topology.c
	$(CC) $(CFLAGS) $^ -o $@

test_topology_oom: $(SRC) tests/test_topology_oom.c
	$(CC) $(CFLAGS) $^ -DKESTREL_TEST_FAIL_FIRST_BUILDER_ALLOC -o  $@
	
test_topology_concurrent: $(SRC) tests/test_topology_concurrent.c
	$(CC) $(CFLAGS) $^ -pthread -o $@

test_topology_growth: tests/test_topology_growth.c src/kestrel_topology.c
	$(CC) $(CFLAGS) $< -o $@

test_topology_realloc_fail: tests/test_topology_realloc_fail.c src/kestrel_topology.c
	$(CC) $(CFLAGS) -DKESTREL_TEST_FAIL_FIRST_BUILDER_REALLOC $< -o $@

clean:
	rm -f test_arena test_tensor test_dtype test_topology test_topology_oom test_topology_concurrent test_topology_growth test_topology_realloc_fail
	
test-sanitize:
	$(MAKE) clean
	$(MAKE) CFLAGS="$(CFLAGS) -fsanitize=address,undefined -fno-omit-frame-pointer" test

test-tsan:
	$(MAKE) clean
	$(MAKE) CFLAGS="$(CFLAGS) -fsanitize=thread -fno-omit-frame-pointer" test_topology_concurrent
	./test_topology_concurrent


.PHONY: test clean test-sanitize test-tsan
