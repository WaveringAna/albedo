"""How the redaction engine fails."""


class EngineError(Exception):
    """A failure named by its code alone; it never carries input text."""

    def __init__(self, code: str) -> None:
        super().__init__(code)
        self.code = code
