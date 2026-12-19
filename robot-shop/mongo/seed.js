// Atlas seed wrapper, run by robot-shop-infra/scripts/seed-data.sh:
//   mongosh "$MONGO_SEED_URI" --file seed.js
// Loads each upstream data file only when its collection is empty, so the job
// is safe to re-run. (The local mongo image loads the same files at init.)
const root = db;   // catalogue.js and users.js reassign the global `db`

function seed(dbName, coll, file) {
  const n = root.getSiblingDB(dbName).getCollection(coll).countDocuments();
  if (n > 0) {
    print(`${dbName}.${coll}: ${n} documents already, skipping`);
    return;
  }
  load(file);
  print(`${dbName}.${coll}: seeded ${root.getSiblingDB(dbName).getCollection(coll).countDocuments()} documents`);
}

seed('catalogue', 'products', '/seed/catalogue.js');
seed('users', 'users', '/seed/users.js');
