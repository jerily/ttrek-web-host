PREFIX ?= /usr/local
TCLSH ?= tclsh9.1
pkgdir = $(DESTDIR)$(PREFIX)/lib/ttrek-web-host0.3.11

.PHONY: install test
install:
	install -d "$(pkgdir)/library"
	cp -R i18n releases "$(pkgdir)/"
	install -m 644 pkgIndex.tcl LICENSE README.md "$(pkgdir)/"
	install -m 644 library/*.tcl "$(pkgdir)/library/"

test:
	@for suite in tests/*.test; do \
		TCLLIBPATH="$(CURDIR) $$TCLLIBPATH" $(TCLSH) "$$suite" || exit 1; \
	done
