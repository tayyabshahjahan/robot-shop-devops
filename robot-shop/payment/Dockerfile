#
# payment — Python / Flask
#
# python:3.9 (EOL Oct 2025, ~1 GB, root, uWSGI compiled from source)
#   -> python:3.13-slim, Gunicorn, pinned dependencies, unprivileged user.
#
# Gunicorn replaces uWSGI: uWSGI is in maintenance mode and needs a C toolchain
# to install, Gunicorn is pure Python, so the slim image needs no compiler.
#
# Dependencies: edit requirements.in, then regenerate the pinned file with
#   docker run --rm -v "$PWD:/app" -w /app python:3.13-slim sh -c \
#     'pip install -r requirements.in && pip freeze --exclude pip > requirements.txt'
#
FROM python:3.13-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1 \
    INSTANA_SERVICE_NAME=payment

# Apply Debian security fixes published since the base image was built.
RUN apt-get update \
 && apt-get upgrade -y --no-install-recommends \
 && rm -rf /var/lib/apt/lists/*

RUN groupadd --system --gid 10001 app \
 && useradd --system --uid 10001 --gid app --no-create-home app

WORKDIR /app

COPY requirements.txt ./
# pip (and the setuptools/urllib3/msgpack copies it bundles) is only needed to
# install; removing it leaves no package manager in the running container.
RUN pip install --root-user-action=ignore -r requirements.txt \
 && pip uninstall -y --root-user-action=ignore pip setuptools wheel

COPY payment.py rabbitmq.py ./

USER 10001

EXPOSE 8080

# One worker per pod, deliberately:
#  - the RabbitMQ publisher holds one connection per worker process;
#  - Prometheus counters are per process, so several workers would make each
#    scrape return a different worker's numbers.
# Scale with more pods (HPA), not more workers.
#
# --no-control-socket: Gunicorn's runtime admin socket defaults to
# ~/.gunicorn/, and this user deliberately has no home directory (it logged
# "Permission denied: '/home/app'"). Kubernetes manages the process
# lifecycle, and the socket would also fail under a read-only root filesystem.
CMD ["gunicorn", "--bind", "0.0.0.0:8080", "--workers", "1", "--timeout", "30", \
     "--graceful-timeout", "20", "--no-control-socket", "--access-logfile", "-", "payment:app"]
