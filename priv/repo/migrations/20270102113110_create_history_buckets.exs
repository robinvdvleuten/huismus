defmodule Huismus.Repo.Migrations.CreateHistoryBuckets do
  use Ecto.Migration

  def up do
    execute """
    CREATE TABLE history_buckets (
      device_id TEXT NOT NULL REFERENCES devices(id) ON DELETE CASCADE,
      capability_key TEXT NOT NULL,
      bucket INTEGER NOT NULL,
      min REAL NOT NULL,
      max REAL NOT NULL,
      sum REAL NOT NULL,
      count INTEGER NOT NULL,
      first REAL NOT NULL,
      first_at INTEGER NOT NULL,
      last REAL NOT NULL,
      last_at INTEGER NOT NULL,
      PRIMARY KEY (device_id, capability_key, bucket)
    ) WITHOUT ROWID
    """

    execute "CREATE INDEX history_buckets_bucket_index ON history_buckets (bucket)"
  end

  def down do
    execute "DROP TABLE history_buckets"
  end
end
