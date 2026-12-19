.PHONY: check test-db

check:
	uv run ruff check src tests
	uv run ruff format --check src tests
	uv run pytest -q

test-db:
	./tests/test-db.sh
