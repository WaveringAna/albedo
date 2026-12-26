SELECT id AS id!,CAST(state IN ('review','ready') AS INTEGER) AS kept! FROM export_jobs
