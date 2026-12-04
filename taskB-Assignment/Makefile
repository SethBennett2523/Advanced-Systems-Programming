# Fallback build without build.zig: plain `zig build-exe` / `zig test` calls.
# Use this if `zig build` breaks on a different Zig version, or to see exactly
# what the compiler is asked to do.
#
#   make            build examples + uptime into zig-out/bin
#   make test       run all unit tests
#   make run ARGS="--once"
#   make CONTEXT=/opt/asp/lib/libcontext.a   link the provided static library
#   make MODE=ReleaseSafe
#   make test NET_TESTS=true   (also tests that need the internet; run `make clean` first)

ZIG     ?= zig
MODE    ?= Debug
CONTEXT ?= ct_lib/context.s
NET_TESTS ?= false
OUT     := zig-out/bin
GEN     := .zig-cache/make
TARGET  := -target x86_64-linux

EXAMPLES := task1_getset task1_stacks task2_fiber_class task2_getcontext_loop task2_fibers task2_data task3_yield task3_prodcons
FIBER_SRC   := $(wildcard src/fiber/*.zig) $(CONTEXT)
MONITOR_SRC := $(wildcard src/monitor/*.zig)
OPTIONS     := $(GEN)/build_options.zig

FIBER_MOD := -Mfiber=src/fiber/root.zig

.PHONY: all examples uptime test run clean
all: examples uptime
examples: $(addprefix $(OUT)/,$(EXAMPLES))
uptime: $(OUT)/uptime

$(OUT) $(GEN):
	mkdir -p $@

$(OPTIONS): | $(GEN)
	printf 'pub const sdbus: bool = false;\npub const net_tests: bool = $(NET_TESTS);\n' > $@

$(OUT)/%: examples/%.zig $(FIBER_SRC) | $(OUT)
	$(ZIG) build-exe -O $(MODE) $(TARGET) --dep fiber -Mroot=$< $(CONTEXT) \
		$(FIBER_MOD) --name $* -femit-bin=$@

$(OUT)/uptime: $(MONITOR_SRC) $(FIBER_SRC) $(OPTIONS) | $(OUT)
	$(ZIG) build-exe -O $(MODE) $(TARGET) --dep fiber --dep build_options \
		-Mroot=src/monitor/main.zig $(CONTEXT) $(FIBER_MOD) \
		-Mbuild_options=$(OPTIONS) --name uptime -femit-bin=$@

test: $(OPTIONS)
	$(ZIG) test $(TARGET) $(CONTEXT) -Mroot=src/fiber/root.zig
	$(ZIG) test $(TARGET) --dep fiber --dep build_options -Mroot=src/monitor/main.zig \
		$(CONTEXT) $(FIBER_MOD) -Mbuild_options=$(OPTIONS)

run: $(OUT)/uptime
	./$(OUT)/uptime $(ARGS)

clean:
	rm -rf zig-out .zig-cache
