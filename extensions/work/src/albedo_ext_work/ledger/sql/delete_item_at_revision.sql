DELETE FROM work WHERE cwd=@workspace AND id=@id AND revision=@revision RETURNING id
