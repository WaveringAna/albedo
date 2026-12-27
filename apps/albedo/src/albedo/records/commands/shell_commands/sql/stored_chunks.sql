SELECT content,offset FROM shell_command_output
WHERE session=CAST(@session AS TEXT) AND id=@id
  AND offset>=COALESCE((SELECT MAX(o.offset) FROM shell_command_output o
                        WHERE o.session=CAST(@session AS TEXT) AND o.id=@id AND o.offset<=@offset),0)
  AND offset<@end_offset AND offset+length(content)>@offset
ORDER BY offset;
