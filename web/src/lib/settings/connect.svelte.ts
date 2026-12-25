import {
  beginAgentEnquiry,
  cancelAgentEnquiry,
  providerModels,
  readAgentEnquiry,
  saveKeyAccount,
  type Account,
  type AgentEnquiry,
  type Model,
  type ProviderSettings,
} from '../api';
import {
  agentChange,
  agentDraft,
  type AgentDraft,
  type ConnectOption,
  freeName,
  keyAccountExtensions,
} from './providers';

const message = (error: unknown) =>
  error instanceof Error ? error.message : String(error);

/** How often a running agent enquiry is read again. */
const enquiryPollMs = 700;

// The steps of connecting a provider (ConnectProvider.svelte). A key save
// or model listing can still be pending when the user presses Back, chooses
// another provider or closes the wizard. Each of those starts a new attempt,
// and a reply that belongs to an older one changes nothing here: otherwise
// an OpenRouter key saved late lands on the Ollama Cloud setup chosen since,
// which the daemon accepts because both are openai accounts.
export class ConnectFlow {
  option = $state<ConnectOption | null>(null);
  step = $state<'choose' | 'credentials' | 'model'>('choose');
  account = $state<string | null>(null);
  form = $state({
    endpoint: '',
    protocol: 'chat_completions',
    key: '',
    project: '',
    location: '',
  });
  /** The agent form, for an option an external agent runs. */
  agent = $state<AgentDraft | null>(null);
  /**
   * Set while the daemon asks the agent which models it has: what the daemon
   * says meanwhile, such as where to finish the agent's sign-in.
   */
  asking = $state<{ message: string } | null>(null);
  /** The models the agent answered, under the names it gives them. */
  agentModels = $state<AgentEnquiry['models']>([]);
  /** The setup name a running enquiry is kept under, to give it up by. */
  #enquiry: string | null = null;
  list = $state<Model[] | null | undefined>(undefined);
  pick = $state({ model: '', effort: '', name: '', start: false });
  busy = $state(false);
  problem = $state('');
  #attempt = 0;
  #settings: () => ProviderSettings;
  #reloadAuth: () => Promise<void>;

  constructor(
    settings: () => ProviderSettings,
    reloadAuth: () => Promise<void>,
  ) {
    this.#settings = settings;
    this.#reloadAuth = reloadAuth;
  }

  #begin() {
    this.#attempt++;
    this.busy = false;
    this.asking = null;
    if (this.#enquiry) {
      // Nothing waits for the answer: the daemon ends the enquiry by itself
      // when this did not reach it.
      void cancelAgentEnquiry(this.#enquiry).catch(() => {});
      this.#enquiry = null;
    }
  }

  choose(next: ConnectOption) {
    this.#begin();
    this.option = next;
    this.problem = '';
    this.account = null;
    this.form = {
      endpoint: next.endpoint ?? '',
      protocol: next.protocol ?? 'chat_completions',
      key: '',
      project: '',
      location: '',
    };
    this.agent = next.agent ? agentDraft(next.agent) : null;
    this.step = 'credentials';
  }

  back() {
    this.#begin();
    this.step = 'choose';
  }

  /** The wizard is gone: nothing still pending may act for it. */
  close() {
    this.#begin();
  }

  /** An account signed in but unused: straight to its model. */
  preset(option: ConnectOption, account: string, endpoint?: string | null) {
    this.choose(option);
    this.form.endpoint = endpoint ?? this.form.endpoint;
    this.account = account;
    this.toModel();
  }

  async credentials() {
    const option = this.option;
    if (!option) return;
    const attempt = this.#attempt;
    this.problem = '';
    if (keyAccountExtensions.has(option.extension) && this.form.key.trim()) {
      this.busy = true;
      try {
        const saved = await saveKeyAccount(
          option.extension,
          this.form.endpoint.trim(),
          this.form.key.trim(),
          option.label,
        );
        // The account exists whatever the user has moved on to; show it.
        await this.#reloadAuth();
        if (attempt !== this.#attempt) return;
        this.account = saved.id;
      } catch (error) {
        if (attempt === this.#attempt) this.problem = message(error);
        return;
      } finally {
        if (attempt === this.#attempt) this.busy = false;
      }
    }
    this.toModel();
  }

  signedIn(accounts: Account[]) {
    this.account = accounts[0]?.id ?? null;
    this.#reloadAuth();
    this.toModel();
  }

  async toModel() {
    const option = this.option;
    if (!option) return;
    const attempt = this.#attempt;
    const settings = this.#settings();
    this.step = 'model';
    this.list = undefined;
    this.pick = {
      model: '',
      effort: '',
      name: freeName(option.name, Object.keys(settings.profiles)),
      start: option.chat !== false && !settings.default_profile,
    };
    if (this.agent) {
      this.list = null;
      await this.#askAgent(option.extension, this.agent, attempt);
      return;
    }
    try {
      const models = await providerModels(
        option.extension,
        option.login ? undefined : this.form.endpoint.trim() || undefined,
      );
      if (attempt !== this.#attempt) return;
      this.list = models;
      if (models.length) this.chooseModel(models[0].id);
    } catch {
      if (attempt === this.#attempt) this.list = null;
    }
  }

  chooseModel(id: string) {
    this.pick.model = id;
  }

  /** Gives up asking the agent and goes back to its form. */
  stopAsking() {
    this.#begin();
    this.step = 'credentials';
  }

  /**
   * Has the daemon ask the agent the form describes which models it has, and
   * follows the enquiry until it answers. The agent may have the person sign
   * in meanwhile. An agent that cannot be asked leaves the form open on why.
   */
  async #askAgent(extension: string, draft: AgentDraft, attempt: number) {
    const change = agentChange(draft);
    if (typeof change === 'string') return this.#unasked(change);
    const name = this.pick.name;
    this.asking = { message: '' };
    this.agentModels = [];
    this.#enquiry = name;
    try {
      let enquiry = await beginAgentEnquiry(name, extension, change);
      while (enquiry.state === 'asking' || enquiry.state === 'signing_in') {
        if (attempt !== this.#attempt) return;
        this.asking = { message: enquiry.message ?? '' };
        await new Promise((resolve) => setTimeout(resolve, enquiryPollMs));
        if (attempt !== this.#attempt) return;
        enquiry = await readAgentEnquiry(name);
      }
      if (attempt !== this.#attempt) return;
      this.#enquiry = null;
      if (enquiry.state !== 'answered')
        return this.#unasked(enquiry.message ?? 'The agent was not asked.');
      // Not every agent has a model setting: with no models its id is typed.
      this.asking = null;
      this.agentModels = enquiry.models;
      this.pick.model = enquiry.models[0]?.id ?? '';
    } catch (error) {
      if (attempt !== this.#attempt) return;
      this.#enquiry = null;
      this.#unasked(message(error));
    }
  }

  #unasked(why: string) {
    this.asking = null;
    this.step = 'credentials';
    this.problem = why;
  }
}
