-- returns: BoundaryRow
SELECT COALESCE((SELECT MAX(seq) FROM transcript WHERE session=@session),0) AS upper!,
COALESCE((SELECT MAX(id) FROM provider_requests WHERE session=@session),0) AS request_upper!;
