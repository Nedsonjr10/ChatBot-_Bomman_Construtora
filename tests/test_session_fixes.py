"""Testes de regressão para 3 correções:

1. `#bot` só vale quando enviado pelo ATENDENTE (from_me), nunca pelo cliente.
2. Palavras-gatilho (oi, ok, valeu...) casam só como palavra INTEIRA
   ("Goiania" não é "oi").
3. `init_db()` funciona em banco novo (sem a tabela `sessions`).

Rodar:  pytest tests/test_session_fixes.py
"""
import os
import sqlite3
import sys

import pytest

sys.path.append(os.path.abspath(os.path.join(os.path.dirname(__file__), "..")))

from src.core import database
from src.core.session import SessionManager, has_word
from src.core.triage import Triage

CLIENT = "bomman"


@pytest.fixture
def env(tmp_path, monkeypatch):
    """Banco temporário e vazio: não toca em data/sessions.db do repositório."""
    monkeypatch.setattr(database, "DB_PATH", str(tmp_path / "data" / "sessions.db"))
    return SessionManager(), Triage()


def send(env, text, phone="5511", from_me=False):
    manager, triage = env
    intent = None if from_me else triage.detect_intent(text)
    result = manager.update_session(
        CLIENT, phone, text, intent, {}, from_me=from_me
    )
    return result, manager.get_session(CLIENT, phone)


# ── Correção 1: #bot só do atendente ─────────────────────────────────────
def test_attendant_can_return_control_to_bot(env):
    send(env, "oi", "A")
    send(env, "3", "A")                                   # pediu atendente
    _, s = send(env, "Olá, aqui é o João", "A", from_me=True)
    assert s["status"] == "AGUARDANDO_HUMANO"
    assert s["data"]["human_intervened"] is True

    result, s = send(env, "#bot", "A", from_me=True)      # atendente devolve
    assert s["status"] == "MENU"
    assert "human_intervened" not in s["data"]
    assert result["action"] == "ADMIN_RESET"

    result, s = send(env, "oi", "A")                      # bot volta a responder
    assert "Bomman Construtora" in result["reply_message"]
    assert s["status"] == "AGUARDANDO_ESCOLHA"


@pytest.mark.parametrize("cmd", ["#bot", "#reset", "#voltar", "  #BOT "])
def test_attendant_command_variants(env, cmd):
    send(env, "oi", "B")
    send(env, "3", "B")
    send(env, "olá", "B", from_me=True)
    _, s = send(env, cmd, "B", from_me=True)
    assert s["status"] == "MENU"


def test_customer_cannot_reactivate_bot_with_command(env):
    send(env, "oi", "C")
    send(env, "3", "C")
    send(env, "olá, sou atendente", "C", from_me=True)

    result, s = send(env, "#bot", "C")                    # CLIENTE digita
    assert result["reply_message"] is None                # segue em silêncio
    assert s["status"] == "AGUARDANDO_HUMANO"
    assert s["data"]["human_intervened"] is True


# ── Correção 2: palavra inteira ──────────────────────────────────────────
def test_city_with_oi_inside_does_not_reset_flow(env):
    send(env, "oi", "D")
    send(env, "1", "D")
    send(env, "1", "D")                                   # Casa do Zero
    result, s = send(env, "Tenho terreno em Goiania", "D")
    assert s["status"] == "AGUARDANDO_HUMANO"             # NÃO voltou ao menu
    assert result["reply_message"] is None


def test_real_greeting_still_resets_flow(env):
    send(env, "oi", "E")
    send(env, "1", "E")                                   # submenu
    for greeting in ["oi", "Boa noite", "menu"]:
        send(env, "1", "E")                               # entra em AGUARDANDO_HUMANO
        result, s = send(env, greeting, "E")
        assert s["status"] == "AGUARDANDO_ESCOLHA", greeting
        assert "Bomman" in result["reply_message"] or "menu" in result["reply_message"].lower()
        send(env, "1", "E")                               # volta ao submenu p/ próxima volta


@pytest.mark.parametrize("text", ["valeu", "Obrigado!", "ok", "valeuuuu", "muito obrigada"])
def test_gratitude_still_acknowledged(env, text):
    send(env, "oi", "F")
    result, _ = send(env, text, "F")
    assert result["action"] == "ACK"


@pytest.mark.parametrize("text", ["book", "tokyo", "incerto"])
def test_gratitude_not_triggered_inside_words(env, text):
    send(env, "oi", "G")
    result, _ = send(env, text, "G")
    assert result["action"] != "ACK"


def test_has_word_unit():
    assert has_word("goiania", ["oi"]) is False
    assert has_word("foi ontem", ["oi"]) is False
    assert has_word("oi tudo bem", ["oi"]) is True
    assert has_word("boa noite", ["boa noite"]) is True
    assert has_word("oiiii", ["oi"]) is True


# ── Correção 3: banco novo ───────────────────────────────────────────────
def test_init_db_on_brand_new_database(tmp_path, monkeypatch):
    path = tmp_path / "nao_existe_ainda" / "sessions.db"
    monkeypatch.setattr(database, "DB_PATH", str(path))
    database.init_db()                                    # antes: OperationalError
    database.save_session(CLIENT, "1", {"status": "MENU"})
    assert database.get_session(CLIENT, "1") == {"status": "MENU"}


def test_init_db_is_idempotent(tmp_path, monkeypatch):
    monkeypatch.setattr(database, "DB_PATH", str(tmp_path / "s.db"))
    database.init_db()
    database.save_session(CLIENT, "1", {"status": "MENU"})
    database.init_db()                                    # 2ª vez não apaga nada
    assert database.get_session(CLIENT, "1") == {"status": "MENU"}


def test_init_db_still_migrates_old_schema(tmp_path, monkeypatch):
    path = tmp_path / "old.db"
    conn = sqlite3.connect(path)
    conn.execute("CREATE TABLE sessions (phone TEXT PRIMARY KEY, data TEXT)")
    conn.execute("INSERT INTO sessions VALUES ('9', '{}')")
    conn.commit()
    conn.close()

    monkeypatch.setattr(database, "DB_PATH", str(path))
    database.init_db()

    conn = sqlite3.connect(path)
    cols = [r[1] for r in conn.execute("PRAGMA table_info(sessions)")]
    tables = {r[0] for r in conn.execute("SELECT name FROM sqlite_master WHERE type='table'")}
    conn.close()
    assert "client_id" in cols
    assert "sessions_old" in tables                       # dados antigos preservados
