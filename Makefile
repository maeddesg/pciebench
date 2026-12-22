CC      ?= gcc
CFLAGS  ?= -O2 -march=native -std=gnu11 -Wall -Wextra
LDLIBS  := -lvulkan -lm
PREFIX  ?= $(HOME)/.local

pciebench: pciebench.c
	$(CC) $(CFLAGS) -o $@ $< $(LDLIBS)

install: pciebench
	install -Dm755 pciebench $(PREFIX)/bin/pciebench

clean:
	rm -f pciebench

.PHONY: install clean
