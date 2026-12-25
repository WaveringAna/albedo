"""Colab assignment payloads as Pydantic models.

The colab plugin imports this module lazily, so loading the plugin at kernel
startup does not pay for Pydantic's import or model build; only a caller that
parses an assignment does. Pydantic stays bundled in the kernel environment for
cells and for this parse. Error messages name these classes, so keep their
names.
"""

from pydantic import (
    AliasChoices,
    BaseModel,
    ConfigDict,
    Field,
    SecretStr,
    field_validator,
)

_VARIANTS = {0: "CPU", 1: "GPU", 2: "TPU"}
_SHAPES = {0: "standard", 1: "highmem"}


class _RuntimeProxyInfo(BaseModel):
    model_config = ConfigDict(extra="ignore", populate_by_name=True)

    url: str | None = None
    token: SecretStr | None = None
    token_expires_in: int | None = Field(
        default=None,
        validation_alias=AliasChoices("tokenExpiresInSeconds", "token_expires_in"),
    )


class _AssignmentPayload(BaseModel):
    model_config = ConfigDict(extra="ignore", populate_by_name=True)

    endpoint: str | None = None
    id: str | None = None
    name: str | None = None
    variant: str = "GPU"
    accelerator: str | None = None
    shape: str = Field(
        default="standard",
        validation_alias=AliasChoices("machineShape", "shape"),
    )
    status: str = "active"
    runtime_proxy_info: _RuntimeProxyInfo | None = Field(
        default=None,
        validation_alias=AliasChoices("runtimeProxyInfo", "runtime_proxy_info"),
    )

    @field_validator("variant", mode="before")
    @classmethod
    def _normalize_variant(cls, value: object) -> object:
        if isinstance(value, int) and not isinstance(value, bool):
            if value in _VARIANTS:
                return _VARIANTS[value]
            raise ValueError("variant enum must be 0 (CPU), 1 (GPU), or 2 (TPU)")
        return value

    @field_validator("shape", mode="before")
    @classmethod
    def _normalize_shape(cls, value: object) -> object:
        if isinstance(value, int) and not isinstance(value, bool):
            if value in _SHAPES:
                return _SHAPES[value]
            raise ValueError("shape enum must be 0 (standard) or 1 (highmem)")
        return value


class _AssignmentsPayload(BaseModel):
    model_config = ConfigDict(extra="ignore", populate_by_name=True)

    assignments: list[_AssignmentPayload]
