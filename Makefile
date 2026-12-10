PREFIX ?= /usr/local
TCLSH ?= tclsh9.1
pkgdir = $(DESTDIR)$(PREFIX)/lib/ttrek-web-host0.2.20

.PHONY: install test
install:
	install -d "$(pkgdir)/library"
	cp -R i18n "$(pkgdir)/"
	install -m 644 pkgIndex.tcl README.md "$(pkgdir)/"
	install -m 644 library/*.tcl "$(pkgdir)/library/"

test:
	TCLLIBPATH="$(CURDIR) $$TCLLIBPATH" $(TCLSH) tests/host.test
