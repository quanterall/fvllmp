.PHONY: all compile test release run clean

all: compile

compile:
	rebar3 compile

test: compile
	rebar3 shell --eval "c("test/run_tests.erl", [{outdir, "_build/default/lib/hybrid_memory_proxy/"}])."
	rebar3 shell --eval "run_tests:main([])."

release:
	rebar3 release

run:
	rebar3 shell --eval "hybrid_memory_proxy_http:start_link()."

clean:
	rebar3 clean

docker-start:
	docker compose -f ../graphiti/docker-compose.yml up -d falkordb

docker-stop:
	docker compose -f ../graphiti/docker-compose.yml down
