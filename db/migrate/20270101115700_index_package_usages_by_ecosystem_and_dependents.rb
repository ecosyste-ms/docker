class IndexPackageUsagesByEcosystemAndDependents < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def change
    add_index :package_usages, [:ecosystem, :dependents_count],
              order: { dependents_count: :desc }, algorithm: :concurrently
  end
end
