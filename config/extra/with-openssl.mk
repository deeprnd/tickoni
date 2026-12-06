# OpenSSL detection: prefer OPT prefix, fall back to pkg-config, then standard paths.
OPENSSL_FOUND:=
OPENSSL_LIBS:=
OPENSSL_CFLAGS:=

ifdef OPT
ifneq (,$(wildcard $(OPT)/lib/libssl.a))
OPENSSL_FOUND:=1
OPENSSL_LIBS=$(OPT)/lib/libssl.a $(OPT)/lib/libcrypto.a
else ifneq (,$(wildcard $(OPT)/lib64/libssl.a))
OPENSSL_FOUND:=1
OPENSSL_LIBS=$(OPT)/lib64/libssl.a $(OPT)/lib64/libcrypto.a
endif
endif

ifeq ($(OPENSSL_FOUND),)
OPENSSL_CFLAGS:=$(shell pkg-config --cflags openssl 2>/dev/null)
OPENSSL_LIBS:=$(shell pkg-config --libs openssl 2>/dev/null)
ifeq ($(OPENSSL_LIBS),)
# pkg-config not available; try standard system paths
ifneq (,$(wildcard /usr/lib/*/libssl.a))
OPENSSL_CFLAGS:=
OPENSSL_LIBS:=-lssl -lcrypto
OPENSSL_FOUND:=1
else ifneq (,$(wildcard /usr/lib64/libssl.a))
OPENSSL_CFLAGS:=
OPENSSL_LIBS:=-lssl -lcrypto
OPENSSL_FOUND:=1
else ifneq (,$(wildcard /usr/lib/libssl.a))
OPENSSL_CFLAGS:=
OPENSSL_LIBS:=-lssl -lcrypto
OPENSSL_FOUND:=1
endif
else
# pkg-config succeeded
OPENSSL_FOUND:=1
endif
endif

ifdef OPENSSL_FOUND
FD_HAS_OPENSSL:=1
CPPFLAGS+=-DFD_HAS_OPENSSL=1 $(OPENSSL_CFLAGS)
else
$(warning "openssl not installed, skipping")
endif
