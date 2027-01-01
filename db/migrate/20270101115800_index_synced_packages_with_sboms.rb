class IndexSyncedPackagesWithSboms < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def change
    add_index :packages, :last_synced_at, where: "has_sbom = true",
              order: { last_synced_at: "DESC NULLS LAST" }, algorithm: :concurrently
  end
end
