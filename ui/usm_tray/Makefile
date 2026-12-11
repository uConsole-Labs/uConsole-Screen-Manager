CC ?= gcc
OUT ?= usm-tray
CFLAGS := -O2 -Wall -Wextra \
  $(shell pkg-config --cflags ayatana-appindicator3-0.1 gtk+-3.0)
LIBS := $(shell pkg-config --libs ayatana-appindicator3-0.1 gtk+-3.0)

all: $(OUT)

$(OUT): usm_tray.c usm_tray_core.c usm_tray_core.h
	$(CC) $(CFLAGS) usm_tray.c usm_tray_core.c -o $@ $(LIBS)

test:
	@tmp=$$(mktemp -d); trap 'rm -rf "$$tmp"' EXIT; \
	$(CC) -O2 -Wall -Wextra usm_tray_core.c test_usm_tray.c \
	  -o "$$tmp/test_usm_tray" && \
	"$$tmp/test_usm_tray" "$$tmp"

clean:
	rm -f $(OUT)

.PHONY: all test clean
