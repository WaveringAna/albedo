import type { components } from '../api.gen';
import { apiClient, atHome, sessionKey, sessionTarget, unwrap } from './client';
import { getSession, requestedSession } from './sessions';

/** One side question exchange: a question asked beside the session's turn, with its answer when it lands. */
export type SideQuestion = components['schemas']['SideQuestion'];

/** Asks a side question with a retry-stable id; the same id and question answer the current exchange and start nothing. */
export async function askSideQuestion(
  sessionId: string,
  questionId: string,
  question: string,
): Promise<SideQuestion> {
  return unwrap(
    await apiClient.PUT('/sessions/{session_id}/side-questions/{question_id}', {
      params: { path: { session_id: sessionId, question_id: questionId } },
      body: { question },
    }),
  ).side_question;
}

export async function patchSideQuestion(
  sessionId: string,
  questionId: string,
  dismissed: boolean,
): Promise<SideQuestion> {
  return unwrap(
    await apiClient.PATCH(
      '/sessions/{session_id}/side-questions/{question_id}',
      {
        params: { path: { session_id: sessionId, question_id: questionId } },
        body: { dismissed },
      },
    ),
  ).side_question;
}

export async function cancelSideQuestion(
  sessionId: string,
  questionId: string,
): Promise<SideQuestion> {
  return unwrap(
    await apiClient.POST(
      '/sessions/{session_id}/side-questions/{question_id}/cancel',
      {
        params: { path: { session_id: sessionId, question_id: questionId } },
        body: {},
      },
    ),
  ).side_question;
}

/**
 * Creates the session a side question continues in, under a caller-chosen
 * id, so a repeated press retries the same creation. A lost response is
 * answered from the created session only when its recorded intent matches.
 */
export async function continueSideQuestion(
  sourceSessionId: string,
  questionId: string,
  newSessionId: string,
): Promise<components['schemas']['Session']> {
  const { machine, id } = sessionTarget(sourceSessionId);
  const target = sessionKey(machine, newSessionId);
  try {
    const created = unwrap(
      await apiClient.PUT('/sessions/{session_id}', {
        params: {
          path: { session_id: target },
          header: { 'If-None-Match': '*' },
        },
        body: {
          kind: 'side_question',
          source_session_id: id,
          side_question_id: questionId,
          name: null,
        },
      }),
    );
    return requestedSession(target, created);
  } catch (error) {
    const existing = await getSession(target).catch(() => null);
    const submitted = existing?.creation?.submitted;
    if (
      existing &&
      submitted?.kind === 'side_question' &&
      submitted.source_session_id === id &&
      submitted.side_question_id === questionId
    )
      return existing;
    throw error;
  }
}

export type ImageUpload = components['schemas']['ImageUpload'];
export type MessageImage = components['schemas']['MessageImage'];
export type Upload = components['schemas']['Upload'];
export type FileUpload = components['schemas']['FileUpload'];

/** a repeat with the same bytes answers the same upload. */
export async function uploadMedia(
  sessionId: string,
  uploadId: string,
  bytes: Blob,
  mimeType: ImageUpload['mime_type'],
): Promise<Upload> {
  return unwrap(
    await apiClient.PUT('/sessions/{session_id}/uploads/{upload_id}', {
      params: { path: { session_id: sessionId, upload_id: uploadId } },
      headers: { 'content-type': mimeType },
      body: bytes as unknown as string,
    }),
  );
}

/** Sends a slash command or skill as an input, with its arguments as a form. */
export async function sendCommand(
  sessionId: string,
  inputId: string,
  commandId: string,
  fields: Record<string, unknown>,
): Promise<unknown> {
  return unwrap(
    await apiClient.PUT('/sessions/{session_id}/inputs/{input_id}', {
      params: { path: { session_id: sessionId, input_id: inputId } },
      body: {
        kind: 'command',
        command_id: commandId,
        arguments: fields as components['schemas']['DynamicJSON'],
      },
    }),
  );
}

function messageBody(
  text: string,
  images: MessageImage[] = [],
  files: FileUpload[] = [],
) {
  return {
    kind: 'message' as const,
    text,
    ...(images.length ? { images } : {}),
    ...(files.length ? { files } : {}),
  };
}

export async function sendMessage(
  sessionId: string,
  inputId: string,
  text: string,
  images: MessageImage[] = [],
  files: FileUpload[] = [],
  observedAnswer?: string,
): Promise<unknown> {
  return unwrap(
    await apiClient.PUT('/sessions/{session_id}/inputs/{input_id}', {
      params: { path: { session_id: sessionId, input_id: inputId } },
      body: {
        ...messageBody(text, images, files),
        observed_answer: observedAnswer,
      } satisfies components['schemas']['MessageInputRequest'],
    }),
  );
}

export type InputHold = components['schemas']['InputHold'];
export type InputEdit = components['schemas']['InputEdit'];

/**
 * Holds a typed message still waiting in the queue, so the agent does not
 * read it while it is edited. Asking again renews the lease, which runs out
 * after `lease_ms` unless renewed. 409 `input_not_waiting`: already read.
 */
export async function holdInput(
  sessionId: string,
  inputId: string,
): Promise<InputHold> {
  return unwrap(
    await apiClient.POST('/sessions/{session_id}/inputs/{input_id}/hold', {
      params: { path: { session_id: sessionId, input_id: inputId } },
      body: {},
    }),
  );
}

/** Lets a held message be read as it was. Idempotent. */
export async function releaseInput(
  sessionId: string,
  inputId: string,
): Promise<void> {
  unwrap(
    await apiClient.DELETE('/sessions/{session_id}/inputs/{input_id}/hold', {
      params: { path: { session_id: sessionId, input_id: inputId } },
    }),
  );
}

/**
 * Replaces a waiting message in place: same id and queue position, hold
 * released. 409 `input_not_waiting` once it was read or cancelled.
 */
export async function editInput(
  sessionId: string,
  inputId: string,
  text: string,
  images: MessageImage[] = [],
  files: FileUpload[] = [],
): Promise<InputEdit> {
  return unwrap(
    await apiClient.POST('/sessions/{session_id}/inputs/{input_id}/edit', {
      params: { path: { session_id: sessionId, input_id: inputId } },
      body: messageBody(text, images, files),
    }),
  );
}

export async function sendContinue(
  sessionId: string,
  inputId: string,
): Promise<unknown> {
  return unwrap(
    await apiClient.PUT('/sessions/{session_id}/inputs/{input_id}', {
      params: { path: { session_id: sessionId, input_id: inputId } },
      body: { kind: 'continue' },
    }),
  );
}

export type QueueItem = components['schemas']['QueueItem'];
export type QueueCollection = components['schemas']['QueueCollection'];

export async function readQueue(
  sessionId: string,
  signal?: AbortSignal,
): Promise<QueueCollection> {
  return unwrap(
    await apiClient.GET('/extensions/mail/sessions/{session_id}/queue', {
      params: { path: { session_id: sessionId } },
      signal,
    }),
  );
}

export async function dropQueued(
  sessionId: string,
  itemId: string,
): Promise<QueueCollection> {
  return unwrap(
    await apiClient.DELETE(
      '/extensions/mail/sessions/{session_id}/queue/{item_id}',
      {
        params: { path: { session_id: sessionId, item_id: itemId } },
        body: {},
      },
    ),
  );
}

export async function moveQueuedFirst(
  sessionId: string,
  itemId: string,
): Promise<QueueCollection> {
  return unwrap(
    await apiClient.POST(
      '/extensions/mail/sessions/{session_id}/queue/{item_id}/first',
      {
        params: { path: { session_id: sessionId, item_id: itemId } },
        body: {},
      },
    ),
  );
}

export async function arrangeQueue(
  sessionId: string,
  ids: string[],
): Promise<QueueCollection> {
  return unwrap(
    await apiClient.PUT('/extensions/mail/sessions/{session_id}/queue/order', {
      params: { path: { session_id: sessionId } },
      body: { ids },
    }),
  );
}

export async function clearQueue(sessionId: string): Promise<QueueCollection> {
  return unwrap(
    await apiClient.DELETE('/extensions/mail/sessions/{session_id}/queue', {
      params: { path: { session_id: sessionId } },
      body: {},
    }),
  );
}

export type QuestionOption = components['schemas']['QuestionOption'];
export type QuestionItem = components['schemas']['QuestionItem'];
export type QuestionSet = components['schemas']['QuestionSet'];
export type QuestionSetList = components['schemas']['QuestionSetList'];

export async function listSessionQuestions(
  sessionId: string,
  status: 'open' | 'all' = 'open',
  signal?: AbortSignal,
): Promise<QuestionSetList> {
  return unwrap(
    await apiClient.GET('/extensions/questions/sessions/{session_id}', {
      params: { path: { session_id: sessionId }, query: { status } },
      signal,
    }),
  );
}

export async function answerQuestionSet(
  setId: string,
  answers: Record<string, unknown>,
  revision?: number,
  session = '',
): Promise<QuestionSet> {
  return unwrap(
    await apiClient.POST('/extensions/questions/sets/{set_id}/answer', {
      ...atHome(sessionTarget(session).machine),
      params: { path: { set_id: setId } },
      body: {
        answers,
        via: 'web',
        ...(revision !== undefined ? { revision } : {}),
      },
    }),
  );
}

/** Starts a suggested session; the reply's option says whether it did. */
export async function startSuggestion(
  setId: string,
  suggestion: number,
  note: string,
  session = '',
): Promise<QuestionSet> {
  return unwrap(
    await apiClient.POST('/extensions/questions/sets/{set_id}/start', {
      ...atHome(sessionTarget(session).machine),
      params: { path: { set_id: setId } },
      body: { suggestion, note, via: 'web' },
    }),
  );
}

/** Says no to a suggested session, sends a note about it, or both. */
export async function replyToSuggestion(
  setId: string,
  suggestion: number,
  note: string,
  decline: boolean,
  session = '',
): Promise<QuestionSet> {
  return unwrap(
    await apiClient.POST('/extensions/questions/sets/{set_id}/reply', {
      ...atHome(sessionTarget(session).machine),
      params: { path: { set_id: setId } },
      body: { suggestion, note, decline, via: 'web' },
    }),
  );
}

export async function dismissQuestionSet(
  setId: string,
  reason = '',
  revision?: number,
  session = '',
): Promise<QuestionSet> {
  return unwrap(
    await apiClient.POST('/extensions/questions/sets/{set_id}/dismiss', {
      ...atHome(sessionTarget(session).machine),
      params: { path: { set_id: setId } },
      body: {
        via: 'web',
        ...(reason ? { reason } : {}),
        ...(revision !== undefined ? { revision } : {}),
      },
    }),
  );
}
