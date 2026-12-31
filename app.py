"""StudyVault: a small campus file-sharing app (Flask + RDS MySQL + S3)."""
import logging
import os
import uuid
from datetime import datetime, timezone
from functools import wraps
from urllib.parse import quote

import bcrypt
import boto3
import pymysql
from botocore.config import Config
from botocore.exceptions import BotoCoreError, ClientError
from flask import (Flask, abort, flash, g, redirect, render_template, request,
                   session, url_for)
from werkzeug.utils import secure_filename

MAX_FILE_BYTES = 10 * 1024 * 1024  # 10 MB, as in the design
LINK_SECONDS = 300                 # presigned links last 5 minutes

app = Flask(__name__)
app.config.update(
    SECRET_KEY=os.environ["SECRET_KEY"],  # same value on every instance
    MAX_CONTENT_LENGTH=MAX_FILE_BYTES + 64 * 1024,  # file plus form overhead
    SESSION_COOKIE_HTTPONLY=True,
    SESSION_COOKIE_SAMESITE="Lax",  # other sites cannot submit our forms
)
logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
log = logging.getLogger("studyvault")

BUCKET = os.environ["S3_BUCKET"]
# On EC2, boto3 gets temporary credentials from LabRole. No keys in the code.
s3 = boto3.client("s3", region_name=os.environ.get("AWS_REGION", "us-east-1"),
                  config=Config(signature_version="s3v4"))


# ---------- database ----------

def db():
    """One connection per request, opened only when it is needed."""
    if "db" not in g:
        options = {}
        if os.environ.get("DB_SSL_CA"):  # set on EC2: verify the RDS certificate
            options = {"ssl_ca": os.environ["DB_SSL_CA"],
                       "ssl_verify_cert": True, "ssl_verify_identity": True}
        g.db = pymysql.connect(
            host=os.environ["DB_HOST"], port=int(os.environ.get("DB_PORT", 3306)),
            user=os.environ["DB_USER"], password=os.environ["DB_PASSWORD"],
            database=os.environ["DB_NAME"], charset="utf8mb4", connect_timeout=5,
            cursorclass=pymysql.cursors.DictCursor, **options)
    return g.db


@app.teardown_appcontext
def close_db(_error):
    connection = g.pop("db", None)
    if connection is not None:
        connection.close()  # anything not committed is rolled back


def query(sql, params=()):
    """Run one parameterised statement and return the cursor."""
    cursor = db().cursor()
    cursor.execute(sql, params)
    return cursor


def now():
    return datetime.now(timezone.utc).replace(tzinfo=None)


# ---------- login ----------

def login_required(view):
    @wraps(view)
    def wrapped(*args, **kwargs):
        if "user_id" not in session:
            return redirect(url_for("login"))
        return view(*args, **kwargs)
    return wrapped


@app.route("/register", methods=["GET", "POST"])
def register():
    if request.method == "GET":
        return render_template("register.html")
    email = request.form.get("email", "").strip().lower()
    name = request.form.get("display_name", "").strip()
    password = request.form.get("password", "").encode()
    problem = None
    if "@" not in email or len(email) > 255:
        problem = "Enter a valid email address."
    elif not name or len(name) > 100:
        problem = "Enter a name of up to 100 characters."
    elif not 8 <= len(password) <= 72:  # bcrypt accepts at most 72 bytes
        problem = "Use a password of 8 to 72 characters."
    if problem:
        flash(problem)
        return render_template("register.html"), 400

    password_hash = bcrypt.hashpw(password, bcrypt.gensalt()).decode()
    try:
        query("INSERT INTO users (email, password_hash, display_name, created_at) "
              "VALUES (%s, %s, %s, %s)", (email, password_hash, name, now()))
        db().commit()
    except pymysql.err.IntegrityError:
        flash("That email is already registered.")
        return render_template("register.html"), 409
    flash("Account created. Please log in.")
    return redirect(url_for("login"))


@app.route("/login", methods=["GET", "POST"])
def login():
    if request.method == "GET":
        return render_template("login.html")
    email = request.form.get("email", "").strip().lower()
    password = request.form.get("password", "").encode()
    user = query("SELECT id, display_name, password_hash FROM users WHERE email = %s",
                 (email,)).fetchone()
    if (not user or len(password) > 72
            or not bcrypt.checkpw(password, user["password_hash"].encode())):
        flash("Wrong email or password.")
        return render_template("login.html"), 401
    session.clear()
    session["user_id"] = user["id"]
    session["display_name"] = user["display_name"]
    return redirect(url_for("list_files"))


@app.post("/logout")
def logout():
    session.clear()
    return redirect(url_for("login"))


# ---------- files ----------

@app.get("/")
@login_required
def list_files():
    files = query("SELECT f.id, f.original_name, f.size_bytes, f.uploaded_at, f.owner_id, "
                  "u.display_name AS uploader FROM files f JOIN users u ON u.id = f.owner_id "
                  "ORDER BY f.uploaded_at DESC, f.id DESC").fetchall()
    return render_template("files.html", files=files)


@app.post("/upload")
@login_required
def upload():
    item = request.files.get("file")
    name = os.path.basename((item.filename or "").replace("\\", "/")) if item else ""
    if not name:
        flash("Choose a file first.")
        return redirect(url_for("list_files"))
    if len(name) > 255:
        flash("That file name is too long.")
        return redirect(url_for("list_files"))
    size = item.seek(0, os.SEEK_END)
    item.seek(0)
    if size > MAX_FILE_BYTES:
        abort(413)

    content_type = (item.mimetype or "application/octet-stream")[:100]
    # uploads/{userId}/{fileId}-{originalName}; the random id keeps every key unique
    safe_name = secure_filename(name)[-150:] or "file"
    key = f"uploads/{session['user_id']}/{uuid.uuid4().hex}-{safe_name}"

    s3.put_object(Bucket=BUCKET, Key=key, Body=item.stream, ContentType=content_type)
    try:
        query("INSERT INTO files (owner_id, original_name, s3_key, size_bytes, content_type, "
              "uploaded_at) VALUES (%s, %s, %s, %s, %s, %s)",
              (session["user_id"], name, key, size, content_type, now()))
        db().commit()
    except pymysql.MySQLError:
        s3.delete_object(Bucket=BUCKET, Key=key)  # do not leave a file with no record
        raise
    log.info("upload ok user=%s key=%s bytes=%s", session["user_id"], key, size)
    flash("File uploaded.")
    return redirect(url_for("list_files"))


def get_file(file_id):
    row = query("SELECT id, owner_id, original_name, s3_key FROM files WHERE id = %s",
                (file_id,)).fetchone()
    return row or abort(404)


@app.get("/files/<int:file_id>/download")
@login_required
def download(file_id):
    row = get_file(file_id)
    link = s3.generate_presigned_url("get_object", ExpiresIn=LINK_SECONDS, Params={
        "Bucket": BUCKET, "Key": row["s3_key"],
        # always download, never open inside the browser
        "ResponseContentDisposition": "attachment; filename*=UTF-8''" + quote(row["original_name"], safe=""),
    })
    log.info("download link user=%s key=%s", session["user_id"], row["s3_key"])
    return redirect(link)


@app.post("/files/<int:file_id>/delete")
@login_required
def delete(file_id):
    row = get_file(file_id)
    if row["owner_id"] != session["user_id"]:
        abort(403)
    query("DELETE FROM files WHERE id = %s", (file_id,))
    s3.delete_object(Bucket=BUCKET, Key=row["s3_key"])  # if this fails, the row stays
    db().commit()
    log.info("delete ok user=%s key=%s", session["user_id"], row["s3_key"])
    flash("File deleted.")
    return redirect(url_for("list_files"))


# ---------- health check and errors ----------

@app.get("/health")
def health():
    """Used by the load balancer. It must not touch the database."""
    return "ok"


def error_page(code, message):
    return render_template("error.html", message=message), code


@app.errorhandler(403)
def forbidden(_error):
    return error_page(403, "You can only delete files that you uploaded.")


@app.errorhandler(404)
def not_found(_error):
    return error_page(404, "That page or file does not exist.")


@app.errorhandler(413)
def too_large(_error):
    return error_page(413, "That file is larger than the 10 MB limit.")


@app.errorhandler(pymysql.MySQLError)
def database_error(error):
    log.error("database error: %s", error)
    return error_page(503, "The database is not available right now. Please try again soon.")


@app.errorhandler(ClientError)
@app.errorhandler(BotoCoreError)
def storage_error(error):
    log.error("storage error: %s", error)
    return error_page(503, "File storage is not available right now. Please try again soon.")
