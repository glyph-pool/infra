import { defaultDeps, handle, type Env } from './app';

// Module Worker entrypoint. Only the default export is a handler; helper
// modules stay free of named runtime exports that workerd would interpret as
// additional entrypoints.
export default {
  fetch(request: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
    return handle(request, env, defaultDeps(ctx));
  },
};
