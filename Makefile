EMACS ?= emacs
TESTS := $(wildcard test/*-test.el)

.PHONY: test
test:
	$(EMACS) -Q --batch -L . $(foreach test,$(TESTS),-l $(test)) -f ert-run-tests-batch-and-exit
