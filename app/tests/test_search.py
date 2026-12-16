import html
from unittest.mock import MagicMock

import pytest
from test_app import client
import main


@pytest.fixture
def db(monkeypatch):
    connection = MagicMock()
    connection.__enter__.return_value = connection
    connection.execute.return_value.fetchall.return_value = []
    monkeypatch.setattr(main.psycopg, "connect", lambda url: connection)
    return connection


@pytest.mark.parametrize("q", ["привет", "", "' OR '1'='1", "%' OR TRUE --", "%_", "O'Reilly"])
def test_search_parameters(db, q):
    response = client.get("/search", params={"q": q})
    assert response.status_code == 200
    db.execute.assert_called_once_with(
        "SELECT text FROM messages WHERE text LIKE %s", ("%" + q + "%",)
    )
    assert response.headers["x-app-version"] == main.APP_VERSION


@pytest.mark.parametrize("q", ["<script>alert(1)</script>", '<img src=x onerror="alert(1)">', "<&\"'"])
def test_search_reflected_xss(db, q):
    response = client.get("/search", params={"q": q})
    assert f"<h1>Поиск: {html.escape(q)}</h1>" in response.text
    assert q not in response.text


def test_search_stored_xss(db):
    payload = "<script>alert(1)</script>"
    db.execute.return_value.fetchall.return_value = [(payload,), ("Привет & мир",)]
    response = client.get("/search", params={"q": "привет"})
    assert payload not in response.text
    assert f"<li>{html.escape(payload)}</li>" in response.text
    assert "<li>Привет &amp; мир</li>" in response.text


def test_search_empty_results(db):
    assert client.get("/search", params={"q": "absent"}).text.endswith("<ul></ul>")


def test_csp_compatible_styles(db):
    page = client.get("/")
    assert "<style>" not in page.text
    assert 'href="/style.css"' in page.text
    response = client.get("/style.css")
    assert response.status_code == 200
    assert response.headers["content-type"].startswith("text/css")
    assert "body {" in response.text


def test_init_db_lock_preserved(db):
    main.init_db()
    assert db.execute.call_args_list[0].args == ("SELECT pg_advisory_xact_lock(42)",)
