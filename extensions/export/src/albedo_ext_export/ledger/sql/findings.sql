-- returns: FindingRow
SELECT line,ord,path,target,category,source,start,stop FROM export_findings WHERE job=@job AND line>=@line_from AND (line,ord)>(@after_line,@after_ord) ORDER BY line,ord LIMIT @limit
