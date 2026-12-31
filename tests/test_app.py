"""Runs against a real MySQL database and a simulated S3 bucket (moto).

Needs DB_HOST, DB_USER, DB_PASSWORD and DB_NAME for a TEST database:
its tables are emptied before every test.
"""
import io
import os
import sys
from pathlib import Path

import boto3
import pymysql
import pytest
from moto import mock_aws

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
os.environ.update(SECRET_KEY="test", S3_BUCKET="test-bucket", AWS_REGION="us-east-1",
                  AWS_ACCESS_KEY_ID="test", AWS_SECRET_ACCESS_KEY="test")


@pytest.fixture
def web(monkeypatch):
    if "test" not in os.environ["DB_NAME"]:
        pytest.exit("DB_NAME must contain 'test', because these tests empty the tables")
    with mock_aws():
        import app as module
        s3 = boto3.client("s3", region_name="us-east-1", config=module.s3.meta.config)
        s3.create_bucket(Bucket="test-bucket")
        monkeypatch.setattr(module, "s3", s3)
        connection = pymysql.connect(
            host=os.environ["DB_HOST"], port=int(os.environ.get("DB_PORT", 3306)),
            user=os.environ["DB_USER"], password=os.environ["DB_PASSWORD"],
            database=os.environ["DB_NAME"], autocommit=True)
        with connection.cursor() as cursor:
            for statement in (ROOT / "schema.sql").read_text().split(";"):
                if statement.strip():
                    cursor.execute(statement)
            cursor.execute("DELETE FROM files")
            cursor.execute("DELETE FROM users")
        module.test_connection = connection
        yield module
        connection.close()


def user(web, email="a@example.com"):
    client = web.app.test_client()
    client.post("/register", data={"email": email, "display_name": email[0], "password": "password1"})
    assert client.post("/login", data={"email": email, "password": "password1"}).status_code == 302
    return client


def send(client, name="notes.pdf", body=b"hello"):
    return client.post("/upload", data={"file": (io.BytesIO(body), name)}, follow_redirects=True)


def rows(web, sql):
    with web.test_connection.cursor() as cursor:
        cursor.execute(sql)
        return cursor.fetchall()


def keys(web):
    return [o["Key"] for o in web.s3.list_objects_v2(Bucket="test-bucket").get("Contents", [])]


def test_password_is_hashed_and_duplicates_refused(web):
    user(web)
    assert rows(web, "SELECT password_hash FROM users")[0][0].startswith("$2b$")
    again = web.app.test_client().post("/register", data={
        "email": "A@example.com", "display_name": "x", "password": "password1"})
    assert again.status_code == 409


@pytest.mark.parametrize("password", ["short", "x" * 73])
def test_bad_password_length_refused(web, password):
    reply = web.app.test_client().post("/register", data={
        "email": "b@example.com", "display_name": "b", "password": password})
    assert reply.status_code == 400


@pytest.mark.parametrize("password", ["wrong-password", "x" * 100, ""])
def test_wrong_login_refused(web, password):
    user(web)
    reply = web.app.test_client().post("/login", data={"email": "a@example.com", "password": password})
    assert reply.status_code == 401


def test_pages_need_login(web):
    client = web.app.test_client()
    for reply in (client.get("/"), send_raw(client), client.get("/files/1/download"),
                  client.post("/files/1/delete")):
        assert reply.status_code == 302 and reply.location == "/login"


def send_raw(client):
    return client.post("/upload", data={"file": (io.BytesIO(b"x"), "x.txt")})


def test_logout(web):
    client = user(web)
    client.post("/logout")
    assert client.get("/").status_code == 302


def test_upload_list_download_delete(web):
    client = user(web)
    assert b"notes.pdf" in send(client).data
    (file_id, owner, key, size), = rows(web, "SELECT id, owner_id, s3_key, size_bytes FROM files")
    assert keys(web) == [key] and key.startswith(f"uploads/{owner}/") and key.endswith("-notes.pdf")
    assert size == 5
    link = client.get(f"/files/{file_id}/download").location
    assert "X-Amz-Expires=300" in link and "X-Amz-Signature" in link
    client.post(f"/files/{file_id}/delete")
    assert keys(web) == [] and rows(web, "SELECT * FROM files") == ()


def test_other_users_can_download_but_not_delete(web):
    send(user(web))
    file_id = rows(web, "SELECT id FROM files")[0][0]
    other = user(web, "b@example.com")
    page = other.get("/").data
    assert b"notes.pdf" in page and b"/delete" not in page
    assert other.get(f"/files/{file_id}/download").status_code == 302
    assert other.post(f"/files/{file_id}/delete").status_code == 403
    assert len(keys(web)) == 1


def test_size_limit(web):
    client = user(web)
    limit = web.MAX_FILE_BYTES
    assert send(client, body=b"x" * limit).status_code == 200
    assert send(client, body=b"x" * (limit + 1)).status_code == 413
    assert send(client, body=b"x" * (limit + 1024 * 1024)).status_code == 413
    assert len(keys(web)) == 1


@pytest.mark.parametrize("name", ["../../etc/passwd", "数据结构 笔记.pdf", "<script>x</script>.txt"])
def test_awkward_file_names(web, name):
    client = user(web)
    page = send(client, name=name)
    assert page.status_code == 200 and b"<script>x</script>" not in page.data
    assert ".." not in keys(web)[0]
    assert client.get(f"/files/{rows(web, 'SELECT id FROM files')[0][0]}/download").status_code == 302


def test_missing_file(web):
    client = user(web)
    assert client.get("/files/999999/download").status_code == 404
    assert b"Choose a file first" in client.post("/upload", data={}, follow_redirects=True).data


def test_health_works_when_database_is_down(web, monkeypatch):
    client = user(web)
    monkeypatch.setenv("DB_PORT", "1")
    assert client.get("/health").status_code == 200
    reply = client.get("/")
    assert reply.status_code == 503 and b"database is not available" in reply.data


def test_failed_record_removes_the_s3_file(web, monkeypatch):
    client = user(web)
    monkeypatch.setenv("DB_PORT", "1")
    assert send(client).status_code == 503
    assert keys(web) == []


def test_failed_s3_delete_keeps_the_record(web, monkeypatch):
    client = user(web)
    send(client)
    file_id = rows(web, "SELECT id FROM files")[0][0]

    def broken(**_):
        raise web.ClientError({"Error": {"Code": "500", "Message": "down"}}, "DeleteObject")
    monkeypatch.setattr(web.s3, "delete_object", broken)
    assert client.post(f"/files/{file_id}/delete").status_code == 503
    assert len(rows(web, "SELECT * FROM files")) == 1
