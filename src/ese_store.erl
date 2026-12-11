%% ese_store.erl
%% Each partition's durable store (specification §13.3, §14.5, REC-002):
%%   {{snap, SatId}, Snapshot}               the owner's state as last committed
%%   {{cmd, SatId, IdempotencyKey}, Outcome, DeadlineNs}   a command's outcome
%%
%% put/3 writes a snapshot and, when given, a command's outcome in one
%% insert, before the owner answers: a command's effect and its record are
%% stored together, so a repeated command finds its outcome even after the
%% owner restarted (exactly-once effects over at-least-once delivery).
%%
%% Outcomes are kept until their command's deadline has passed (prune/2): a
%% command repeated after that is rejected as expired anyway. Owners refuse
%% commands whose deadline is beyond command_horizon_s (default 1 h), so the
%% ledger holds at most that horizon's commands.
%%
%% With the app env store_dir set, a partition's store is a dets file there
%% and survives a node restart; without it, an ETS table owned by the
%% application's supervisor, which survives owner and keeper restarts only.
%% The table is opened by the partition's keeper (ese_keeper).
-module(ese_store).

-export([open/1, close/1, put/3, snapshot/1, outcome/2, prune/2, durable/0, delete/1, ids/1]).

name(N) -> ese:store_table(N).

durable() -> application:get_env(ese, store_dir, undefined) =/= undefined.

open(N) ->
    case application:get_env(ese, store_dir) of
        {ok, Dir} ->
            File = filename:join(Dir, "partition-" ++ integer_to_list(N) ++ ".dets"),
            ok = filelib:ensure_dir(File),
            {ok, _} = dets:open_file(name(N), [{file, File}, {type, set}, {repair, true}]),
            ok;
        undefined ->
            ok          %% the ETS table is created by ese_sup, so it outlives keepers
    end.

close(N) ->
    case durable() of
        true -> dets:close(name(N));
        false -> ok
    end.

%% Snapshot: the owner's state map; Cmd: undefined | {Key, Outcome, DeadlineNs}.
put(SatId, Snapshot, Cmd) ->
    T = name(ese:partition(SatId)),
    Objs = [{{snap, SatId}, Snapshot} | case Cmd of
                                           undefined -> [];
                                           {Key, Outcome, Dl} -> [{{cmd, SatId, Key}, Outcome, Dl}]
                                       end],
    case durable() of
        true -> ok = dets:insert(T, Objs);
        false -> true = ets:insert(T, Objs), ok
    end.

snapshot(SatId) ->
    case lookup(SatId, {snap, SatId}) of
        [{_, Snap}] -> {ok, Snap};
        [] -> none
    end.

outcome(SatId, Key) ->
    case lookup(SatId, {cmd, SatId, Key}) of
        [{_, Outcome, _}] -> {ok, Outcome};
        [] -> none
    end.

%% A satellite gone for good: its snapshot and outcomes.
delete(SatId) ->
    T = name(ese:partition(SatId)),
    Spec = [{{{cmd, SatId, '_'}, '_', '_'}, [], [true]}],
    case durable() of
        true -> dets:delete(T, {snap, SatId}), dets:select_delete(T, Spec), ok;
        false -> ets:delete(T, {snap, SatId}), ets:select_delete(T, Spec), ok
    end.

%% The ids of the entities with a snapshot in partition N.
ids(N) ->
    Spec = [{{{snap, '$1'}, '_'}, [], ['$1']}],
    case durable() of
        true -> dets:select(name(N), Spec);
        false -> ets:select(name(N), Spec)
    end.

%% Forget outcomes whose deadline is before NowNs.
prune(N, NowNs) ->
    Spec = [{{{cmd, '_', '_'}, '_', '$1'}, [{'<', '$1', NowNs}], [true]}],
    case durable() of
        true -> dets:select_delete(name(N), Spec);
        false -> ets:select_delete(name(N), Spec)
    end.

lookup(SatId, Key) ->
    T = name(ese:partition(SatId)),
    case durable() of
        true -> dets:lookup(T, Key);
        false -> ets:lookup(T, Key)
    end.
