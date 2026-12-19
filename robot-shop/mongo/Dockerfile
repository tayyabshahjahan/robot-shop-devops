# Local compose only (AWS uses MongoDB Atlas, which runs 8.0). Same major
# version locally so driver/server compatibility is tested before Atlas.
FROM mongo:8.0

COPY catalogue.js users.js /docker-entrypoint-initdb.d/

