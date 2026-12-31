# StudyVault

A small campus file-sharing site for the CSC3074 Cloud Computing project. Students register, log in,
upload files of up to 10 MB, see everything that has been shared, download files, and delete their own.

## How it works

- `app.py`: Flask app, served by Gunicorn on port 3000 behind an Application Load Balancer.
- Files go to a private S3 bucket. Names, sizes and owners go to RDS MySQL (`schema.sql`).
- Downloads redirect to an S3 link that expires after 5 minutes.
- Logins are kept in a signed cookie, so any instance can serve any request.
- `/health` is for the load balancer. It does not touch the database.

S3 keys are `uploads/{userId}/{fileId}-{originalName}`, where `fileId` is a random id.

## Deploy (AWS CloudShell, us-east-1)

    cd deploy
    bash network.sh                          # VPC, subnets, routes, security groups
    bash security-ops.sh storage             # S3 bucket, bucket policy, secrets in SSM
    bash security-ops.sh alerts you@email    # alert emails
    bash security-ops.sh database            # RDS MySQL 8.4
    bash scaling.sh template REPO_URL TAG    # launch template
    bash scaling.sh first                    # one test instance; then run init_db.py on it
    bash scaling.sh balancer                 # load balancer and Auto Scaling Group
    bash security-ops.sh alarms              # 4 alarms and the dashboard

On the test instance, once:

    sudo /opt/studyvault/venv/bin/python /opt/studyvault/deploy/init_db.py

End a session with `bash scaling.sh stop` and begin the next with `bash scaling.sh start`.

`python3 load_test.py http://LOAD-BALANCER-ADDRESS` runs the scaling and failover tests.
`bash cleanup.sh` permanently deletes everything, for after grading.

## Tests

The tests need a MySQL database whose name contains `test`. Its tables are emptied.

    docker run -d -p 3306:3306 -e MYSQL_ROOT_PASSWORD=localpass -e MYSQL_DATABASE=studyvault_test mysql:8.4
    pip install -r requirements.txt pytest "moto[s3]"
    # set DB_HOST=127.0.0.1 DB_USER=root DB_PASSWORD=localpass DB_NAME=studyvault_test
    python -m pytest tests

## Credits

Libraries: Flask, Gunicorn, PyMySQL, bcrypt, boto3, cryptography (tests: pytest, moto).
AI disclosure: the first version of the code and scripts was written with Claude (Anthropic).
