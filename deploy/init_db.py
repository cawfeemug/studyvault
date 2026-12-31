"""Create the tables and a limited database user. Run once, on an EC2 instance:

    sudo /opt/studyvault/venv/bin/python /opt/studyvault/deploy/init_db.py
"""
from pathlib import Path

import boto3
import pymysql

ssm = boto3.client("ssm", region_name="us-east-1")


def setting(name):
    return ssm.get_parameter(Name=f"/studyvault/{name}", WithDecryption=True)["Parameter"]["Value"]


def main():
    database, app_user = setting("DB_NAME"), setting("DB_USER")
    connection = pymysql.connect(
        host=setting("DB_HOST"), user="admin", password=setting("admin/DB_PASSWORD"),
        database=database, autocommit=True,
        ssl_ca="/etc/studyvault-rds.pem", ssl_verify_cert=True, ssl_verify_identity=True)
    with connection, connection.cursor() as cursor:
        schema = (Path(__file__).resolve().parent.parent / "schema.sql").read_text()
        for statement in schema.split(";"):
            if statement.strip():
                cursor.execute(statement)
        # The app only reads, adds and deletes rows, so that is all it may do.
        cursor.execute("CREATE USER IF NOT EXISTS %s@'%%' IDENTIFIED BY %s REQUIRE SSL",
                       (app_user, setting("DB_PASSWORD")))
        cursor.execute(f"GRANT SELECT, INSERT, DELETE ON `{database}`.* TO %s@'%%'", (app_user,))
        cursor.execute("SHOW TABLES")
        print("Tables:", ", ".join(row[0] for row in cursor.fetchall()))
        cursor.execute("SHOW STATUS LIKE 'Ssl_cipher'")
        print("Encrypted connection:", cursor.fetchone()[1])


if __name__ == "__main__":
    main()
