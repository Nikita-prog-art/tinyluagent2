LUAJIT ?= luajit
IMAGE ?= tinyluagent2:local

.PHONY: test test-docker run context_dump clean

test:
	$(LUAJIT) tests/run.lua

test-docker:
	docker build -t $(IMAGE) .
	docker run --rm $(IMAGE) --version
	docker run --rm --entrypoint sh -v "$$PWD":/workspace -w /workspace $(IMAGE) -c 'luajit tests/run.lua'

run:
	$(LUAJIT) agent.lua

context_dump:
	$(LUAJIT) dev/make_context_dump.lua

clean:
	rm -rf .agent
