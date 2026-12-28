package app

import (
	"context"
	"errors"
	"fmt"
	"slices"
	"strings"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/platform/config"
)

// providerModels is one configured provider and the model ids it offers.
type providerModels struct {
	provider string
	models   []string
}

// modelChoice is a model id and the provider that serves it.
type modelChoice struct {
	provider string
	model    string
}

// configuredModels lists every provider's models, the active provider first.
// Keep known defaults and readable catalogs so a prompt can still use them.
func configuredModels(ctx context.Context, conn *daemon.Connection, profiles config.Profiles) ([]providerModels, error) {
	var catalogErr error
	names := profiles.ChatNames()
	listed := make([]providerModels, 0, len(names))
	for _, name := range names {
		settings := profiles.Providers[name]
		models := []string{settings.Model}
		catalog, err := daemon.ListProfileModels(ctx, conn, settings)
		if err != nil {
			if ctx.Err() != nil {
				return nil, ctx.Err()
			}
			catalogErr = errors.Join(catalogErr, fmt.Errorf("provider %s: %w", name, err))
		}
		for _, model := range catalog {
			if !slices.Contains(models, model.ID) {
				models = append(models, model.ID)
			}
		}
		listed = append(listed, providerModels{name, slices.DeleteFunc(models, func(id string) bool { return id == "" })})
	}
	return listed, catalogErr
}

// chooseModel resolves a model the way the daemon resolves an agent's model:
// provider/model picks the provider, and a bare id comes from the active
// provider, else from the one provider that offers it. Only exact ids match.
func chooseModel(listed []providerModels, active, requested string) (modelChoice, error) {
	for _, p := range listed {
		if model, ok := strings.CutPrefix(requested, p.provider+"/"); ok {
			if !slices.Contains(p.models, model) {
				return modelChoice{}, fmt.Errorf("provider %s does not offer model %s; run albedo models to see the models you can use", p.provider, model)
			}
			return modelChoice{p.provider, model}, nil
		}
	}
	var offering []string
	for _, p := range listed {
		if slices.Contains(p.models, requested) {
			offering = append(offering, p.provider)
		}
	}
	switch {
	case len(offering) == 0:
		return modelChoice{}, fmt.Errorf("no configured provider offers model %s; run albedo models to see the models you can use", requested)
	case slices.Contains(offering, active):
		return modelChoice{active, requested}, nil
	case len(offering) == 1:
		return modelChoice{offering[0], requested}, nil
	}
	return modelChoice{}, fmt.Errorf("model %s is offered by %s; choose one with provider/model", requested, strings.Join(offering, ", "))
}

// switchModel moves an idle session to the chosen model without making it the
// default for new sessions.
func switchModel(ctx context.Context, conn *daemon.Connection, sessionID string, choice modelChoice, attachmentToken string) error {
	return switchModelAccess(ctx, conn, sessionID, choice, attachmentToken, nil)
}

func accessValue(access *string) string {
	if access == nil {
		return ""
	}
	return *access
}

func switchModelAccess(ctx context.Context, conn *daemon.Connection, sessionID string, choice modelChoice, attachmentToken string, access *string) error {
	configuration, err := daemon.GetSessionConfiguration(ctx, conn, sessionID)
	if err != nil {
		return err
	}
	_, err = daemon.SelectModel(ctx, conn, sessionID, daemon.ModelSelectionRequest{Model: choice.model, Provider: choice.provider, ETag: configuration.ETag, AttachmentToken: attachmentToken, CyberAccess: access})
	return err
}

func (s *Service) Models(ctx context.Context) ([]string, error) {
	conn, err := s.Connect(ctx)
	if err != nil {
		return nil, err
	}
	profiles, err := daemon.ProviderProfiles(ctx, conn)
	if err != nil {
		return nil, err
	}
	var models []string
	listed, err := configuredModels(ctx, conn, profiles)
	if err != nil {
		return nil, err
	}
	for _, p := range listed {
		for _, model := range p.models {
			models = append(models, p.provider+"/"+model)
		}
	}
	return models, nil
}
