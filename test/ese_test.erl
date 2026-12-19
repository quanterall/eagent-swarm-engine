%% ese_test.erl
%% eSE on its own, with the test entity (ese_test_entity, ese_test_rules):
%% owners, commands, the Safety Validator, safe hold, the clock, recovery,
%% managers and procedures.
-module(ese_test).
-include_lib("eunit/include/eunit.hrl").
-export([model_call/1]).

-define(S, 1_000_000_000).

engine_test_() ->
    {foreach, fun setup/0, fun cleanup/1,
     [fun commands_at_the_current_version/0,
      fun actuation_through_the_validator/0,
      fun faults_alerts_and_safe_hold/0,
      fun the_clock_moves_every_entity/0,
      fun a_killed_owner_comes_back/0,
      fun a_goal_reaches_every_entity_once/0,
      fun aggregates_reach_the_manager/0,
      fun a_procedure_acts_through_the_validator/0,
      fun a_refused_procedure_action_reaches_the_entity/0,
      fun deferred_until_fresh_telemetry/0,
      fun an_eagent_owners_profile/0,
      fun readings_reach_the_owner_agent/0,
      fun the_device_api/0,
      fun an_incident_asks_the_domains_model/0,
      fun a_failed_model_gives_the_domains_rules/0,
      fun the_domains_budget_levels/0, fun the_domains_goal_timeouts/0]}.

not_configured_test() ->
    application:unset_env(ese, entity),
    ?assertError({ese_not_configured, entity}, ese_entity:module()).

setup() ->
    application:load(ese),
    application:set_env(ese, entity, ese_test_entity),
    application:set_env(ese, safety_rules, ese_test_rules),
    application:set_env(ese, partitions, 4),
    application:set_env(ese, metrics, false),
    {ok, Sup} = ese_sup:start_link(),
    unlink(Sup),
    Sup.

cleanup(Sup) ->
    catch ese_clock:stop(),
    Ref = monitor(process, Sup),
    exit(Sup, shutdown),
    receive {'DOWN', Ref, _, _, _} -> ok end,
    [application:unset_env(ese, K) || K <- [entity, safety_rules, partitions, metrics, safety_policy, agent,
                                            eagent_owners, eagent_device_api, eagent_owner_name, model_backend]],
    catch ets:delete(ese_test_eagent),
    persistent_term:erase({ese_safety, policy}).

start(Id) -> start(Id, #{}).
start(Id, Extra) -> {ok, P} = ese:start_entity(maps:merge(#{id => Id, sim_ns => 0}, Extra)), P.

status(P) -> gen_server:call(P, status).

cmd(P, Key, Type, Payload) ->
    #{state_version := V, sim_ns := Now, manager_epoch := E} = status(P),
    gen_server:call(P, {command, #{command_id => Key, idempotency_key => Key, type => Type, expected_state_version => V,
                                   source_epoch => E, deadline_sim_ns => Now + 600 * ?S, payload => Payload}}).

clock(StepS) -> {ok, C} = ese_clock:start_link(#{run_id => <<"t">>, step_ns => StepS * ?S}), unlink(C).

commands_at_the_current_version() ->
    P = start(<<"a">>),
    #{state_version := V0, lifecycle := active} = status(P),
    {accepted, #{state_version := V1}} = cmd(P, <<"g1">>, set_goal, #{goal_type => none}),
    ?assertEqual(V0 + 1, V1),
    %% the same key again: the first outcome, no second effect
    {duplicate, _} = cmd(P, <<"g1">>, set_goal, #{goal_type => none}),
    #{state_version := V1} = status(P),
    %% an older version is refused
    {rejected, #{reason_codes := [stale_state_version]}} =
        gen_server:call(P, {command, #{command_id => <<"old">>, idempotency_key => <<"old">>, type => set_goal,
                                       expected_state_version => V0, source_epoch => 0,
                                       deadline_sim_ns => 600 * ?S, payload => #{}}}),
    {rejected, #{reason_codes := [unknown_command]}} = cmd(P, <<"x">>, fly, #{}).

actuation_through_the_validator() ->
    P = start(<<"b">>),
    {accepted, #{decision := approved, policy_version := <<"test-policy-1">>}} = cmd(P, <<"p1">>, push, #{dv => 1.5}),
    #{v := 1.5, fuel := 8.5, pushes := 1} = status(P),
    {rejected, #{reason_codes := [dv_too_large]}} = cmd(P, <<"p2">>, push, #{dv => 3.0}),
    {rejected, #{reason_codes := [malformed]}} = cmd(P, <<"p3">>, push, #{}),
    #{pushes := 1} = status(P).

faults_alerts_and_safe_hold() ->
    P = start(<<"c">>),
    ok = gen_server:call(P, {fault, break}),
    #{lifecycle := degraded, alerts := [broken]} = status(P),
    {rejected, #{reason_codes := [broken]}} = cmd(P, <<"p">>, push, #{dv => 1.0}),
    ok = gen_server:call(P, {fault, clear}),
    #{lifecycle := active, alerts := []} = status(P),
    %% safe hold: no actuation until resumed (essential commands still accepted)
    {accepted, _} = cmd(P, <<"h">>, safe_hold, #{}),
    {rejected, #{reason_codes := [safe_hold]}} = cmd(P, <<"p2">>, push, #{dv => 1.0}),
    {accepted, _} = cmd(P, <<"r">>, resume, #{}),
    #{lifecycle := active} = status(P),
    %% a state that is not valid: safe hold, and a resume does not lift it
    ok = gen_server:call(P, {fault, invalid}),
    #{lifecycle := safe_hold} = status(P),
    {accepted, _} = cmd(P, <<"r2">>, resume, #{}),
    #{lifecycle := safe_hold} = status(P).

the_clock_moves_every_entity() ->
    Ps = [start(<<"m", (integer_to_binary(I))/binary>>, #{v => float(I)}) || I <- lists:seq(1, 20)],
    clock(10),
    {ok, _} = ese_clock:step(3),
    [?assertEqual(float(I) * 30.0, maps:get(x, gen_server:call(P, physics_state)))
     || {I, P} <- lists:zip(lists:seq(1, 20), Ps)],
    #{sim_ns := 30000000000} = ese_clock:now().

a_killed_owner_comes_back() ->
    P = start(<<"k">>),
    {accepted, _} = cmd(P, <<"p">>, push, #{dv => 1.0}),
    #{state_version := V, v := 1.0, fuel := 9.0} = status(P),
    exit(P, kill),
    wait(fun() -> case ese:whereis(<<"k">>) of Q when is_pid(Q) -> Q =/= P andalso is_process_alive(Q); _ -> false end end, 200),
    Q = ese:whereis(<<"k">>),
    #{state_version := V, v := 1.0, fuel := 9.0} = status(Q),
    %% and its command's outcome survived with it
    {duplicate, _} = cmd(Q, <<"p">>, push, #{dv => 1.0}).

a_goal_reaches_every_entity_once() ->
    Ids = [<<"e", (integer_to_binary(I))/binary>> || I <- lists:seq(1, 12)],
    _ = [start(Id, #{cluster_mgr => <<"cl">>, manager_epoch => 1}) || Id <- Ids],
    {ok, _} = ese_mgr_sup:start_mgr(#{id => <<"cl">>, level => cluster, children => Ids, child_kind => entity,
                                      epoch => 1}),
    Goal = #{goal_id => <<"g">>, payload => #{goal_type => hold_position, x => 0.0}, deadline_sim_ns => 3600 * ?S},
    {ok, #{accepted := 12, rejected := 0}} = ese_mgr:run_goal(<<"cl">>, Goal, 5000),
    #{objective := #{goal_type := hold_position}} = status(ese:whereis(<<"e3">>)),
    {ok, #{accepted := 0, duplicate := 12}} = ese_mgr:run_goal(<<"cl">>, Goal, 5000).

aggregates_reach_the_manager() ->
    Ids = [<<"f", (integer_to_binary(I))/binary>> || I <- lists:seq(1, 5)],
    _ = [start(Id, #{cluster_mgr => <<"cf">>, manager_epoch => 1, fuel => 4.0}) || Id <- Ids],
    {ok, _} = ese_mgr_sup:start_mgr(#{id => <<"cf">>, level => cluster, children => Ids, child_kind => entity,
                                      epoch => 1}),
    clock(10),
    {ok, _} = ese_clock:step(1),
    wait(fun() -> case ese_mgr:info(<<"cf">>) of #{latest := {T, _, _}} -> T =:= 10 * ?S; _ -> false end end, 200),
    #{latest := {_, #{n := 5, active := 5, fuel_sum := Sum}, _}} = ese_mgr:info(<<"cf">>),
    ?assert(abs(Sum - 20.0) < 1.0e-9).

a_procedure_acts_through_the_validator() ->
    %% the events' table belongs to whoever runs the run (here a holder for this test)
    Me = self(),
    Holder = spawn(fun() -> ok = ese_events:init(), Me ! events_ready, receive stop -> ok end end),
    receive events_ready -> ok end,
    P = start(<<"h">>, #{x => 0.0}),
    {accepted, _} = cmd(P, <<"goal">>, set_goal, #{goal_type => hold_position, x => 10.0}),
    clock(1),
    {ok, _} = ese_clock:step(1),
    #{v := 0.5, pushes := 1} = status(P),
    [#{entity_ids := [<<"h">>], payload := #{dv := 0.5}}] = ese_events:since(0, [procedure_push], 100),
    persistent_term:erase({ese_events, seq}),
    Holder ! stop.

a_refused_procedure_action_reaches_the_entity() ->
    application:set_env(ese, safety_policy, #{max_dv => 0.4}),
    ese_safety:load_policy(),
    P = start(<<"r">>, #{x => 0.0}),
    {accepted, _} = cmd(P, <<"goal">>, set_goal, #{goal_type => hold_position, x => 10.0}),
    clock(1),
    {ok, _} = ese_clock:step(1),
    #{v := +0.0, pushes := 0, rejected := {push, [dv_too_large]}} = status(P).

deferred_until_fresh_telemetry() ->
    application:set_env(ese, safety_policy, #{telemetry_max_age_s => 60}),
    ese_safety:load_policy(),
    P = start(<<"d">>),
    clock(120),
    {ok, _} = ese_clock:step(1),                        %% its last telemetry is now 120 s old
    {deferred, #{reason_codes := [stale_telemetry]}} = cmd(P, <<"p">>, push, #{dv => 1.0}),
    #{pushes := 0, deferred := [<<"p">>]} = status(P),
    ok = gen_server:call(P, {telemetry, #{sim_ns => 120 * ?S, temp => 21.0}}),
    #{pushes := 1, deferred := []} = status(P).

%% -- full eagent owners (eagent's API stood in for by test/device_*.erl) ------------

eagent(Extra) ->
    _ = (catch ets:delete(ese_test_eagent)),
    ets:new(ese_test_eagent, [named_table, public, ordered_set]),
    application:set_env(ese, agent, ese_test_entity),
    [application:set_env(ese, K, V) || {K, V} <- Extra].

an_eagent_owners_profile() ->
    eagent([]),
    P0 = ese_eagent:profile(#{id => <<"a1">>, cluster_mgr => <<"c1">>}),
    #{<<"kind">> := <<"device">>, <<"name">> := <<"Point a1">>, <<"depends_on">> := [<<"c1">>, <<"line">>],
      <<"metrics">> := [#{<<"name">> := <<"fuel">>, <<"min">> := 1.0}], <<"instructions">> := I0} = P0,
    ?assertEqual(<<"You are the owner agent of test point a1. Read its metrics with device_metrics (device \"a1\") "
                   "before answering. Answer briefly.">>, I0),
    ?assertNot(is_map_key(<<"api_base_url">>, P0)),
    %% with the device API: its address, write access, the owner who approves, and the manual
    application:set_env(ese, eagent_device_api, <<"http://127.0.0.1:1/ents">>),
    application:set_env(ese, eagent_owner_name, <<"alice">>),
    #{<<"api_base_url">> := <<"http://127.0.0.1:1/ents/a1">>, <<"api_access">> := <<"read_write">>,
      <<"owner">> := #{<<"name">> := <<"alice">>}, <<"instructions">> := I1} = ese_eagent:profile(#{id => <<"a1">>}),
    ?assertMatch({_, _}, binary:match(I1, <<"POST /commands">>)),
    ok = ese_eagent:attach(#{id => <<"a1">>}),
    ok = ese_eagent:attach_group(<<"c1">>, #{name => <<"Cluster c1">>, description => <<"d">>, instructions => <<"i">>}),
    [{_, #{<<"kind">> := <<"component">>}}] = ets:lookup(ese_test_eagent, {profile, <<"c1">>}),
    %% eSE's monitor defaults, under the domain's own (its profile part's monitor)
    #{<<"monitor">> := #{<<"every_minutes">> := 1, <<"cooldown_minutes">> := 10, <<"window_minutes">> := 1}} = P0,
    #{<<"monitor">> := #{<<"every_minutes">> := 1, <<"cooldown_minutes">> := 10, <<"window_minutes">> := 5,
                         <<"judge">> := <<"window">>}} = ese_eagent:profile(#{id => <<"watched">>}).

readings_reach_the_owner_agent() ->
    eagent([{eagent_owners, true}]),
    _ = start(<<"r1">>, #{v => 2.0}),
    _ = start(<<"full-1">>),
    R0 = ese_eagent:rejected(),
    clock(10),
    {ok, _} = ese_clock:step(2),
    [#{<<"x">> := 20.0, <<"fuel">> := 10.0}, #{<<"x">> := 40.0}] =
        [R || {{readings, <<"r1">>, _}, R} <- ets:tab2list(ese_test_eagent)],
    %% readings eagent refuses are counted
    ?assertEqual(R0 + 4, ese_eagent:rejected()).

the_device_api() ->
    eagent([]),
    _ = start(<<"api">>),
    {200, #{id := <<"api">>, lifecycle := active}} = ese_device_api:handle(<<"GET">>, <<"api">>, <<"status">>, <<>>),
    {200, #{status := accepted}} = ese_device_api:handle(<<"POST">>, <<"api">>, <<"commands">>, <<"{\"type\": \"push\", \"dv\": 1}">>),
    {200, #{pushes := 1}} = ese_device_api:handle(<<"GET">>, <<"api">>, <<"status">>, <<>>),
    %% the Safety Validator still decides
    {409, #{status := rejected, reason_codes := [dv_too_large]}} =
        ese_device_api:handle(<<"POST">>, <<"api">>, <<"commands">>, <<"{\"type\": \"push\", \"dv\": 9}">>),
    {200, #{pong := true}} = ese_device_api:handle(<<"POST">>, <<"api">>, <<"commands">>, <<"{\"type\": \"ping\"}">>),
    {400, _} = ese_device_api:handle(<<"POST">>, <<"api">>, <<"commands">>, <<"{\"type\": \"fly\"}">>),
    {400, _} = ese_device_api:handle(<<"POST">>, <<"api">>, <<"commands">>, <<"not json">>),
    {200, #{status := accepted}} = ese_device_api:handle(<<"POST">>, <<"api">>, <<"commands">>, <<"{\"type\": \"safe_hold\"}">>),
    {200, #{lifecycle := safe_hold}} = ese_device_api:handle(<<"GET">>, <<"api">>, <<"status">>, <<>>),
    {404, #{error := unknown_entity}} = ese_device_api:handle(<<"GET">>, <<"nobody">>, <<"status">>, <<>>).

%% A cluster manager whose aggregate shows a degraded entity opens one incident and asks
%% the model through the gate: with the domain's own prompt (incident_prompt/2) and the
%% domain's own model ({module, M}: M:model_call/1).
an_incident_asks_the_domains_model() ->
    incident_with({module, ?MODULE}, <<"ci">>),
    #{incident := #{analysis := A, path := model}} = ese_mgr:info(<<"ci">>),
    ?assertEqual(<<"test model: incident in ci, 1 of 3 points with alerts">>, A).

%% A model that fails: the no-model path, in the domain's words (incident_rules/1).
a_failed_model_gives_the_domains_rules() ->
    incident_with({module, ese_test_no_such_model}, <<"cj">>),
    #{incident := #{analysis := A, path := no_model, reason := model_failed}} = ese_mgr:info(<<"cj">>),
    ?assertEqual(<<"rules: 1 degraded of 3">>, A).

incident_with(Backend, Mgr) ->
    application:set_env(ese, model_backend, Backend),
    ok = supervisor:terminate_child(ese_sup, ese_model),
    {ok, _} = supervisor:restart_child(ese_sup, ese_model),
    Ids = [<<Mgr/binary, (integer_to_binary(I))/binary>> || I <- lists:seq(1, 3)],
    Ps = [start(Id, #{cluster_mgr => Mgr, manager_epoch => 1}) || Id <- Ids],
    {ok, _} = ese_mgr_sup:start_mgr(#{id => Mgr, level => cluster, children => Ids, child_kind => entity, epoch => 1}),
    ok = gen_server:call(hd(Ps), {fault, break}),
    clock(10),
    {ok, _} = ese_clock:step(1),
    wait(fun() -> case ese_mgr:info(Mgr) of #{incident := #{analysis := A}} -> A =/= pending; _ -> false end end, 250).

%% eSE's levels are the domain's: the defaults (entity: no model; cluster), and any level
%% model_budget names, taken as it gives it (a partial one completed).
the_domains_budget_levels() ->
    #{per_sim_minute := 0} = ese_model:budget(entity),
    #{per_sim_minute := 60, concurrent := 4} = ese_model:budget(cluster),
    #{per_sim_minute := 0} = ese_model:budget(plane),            %% the satellites' name: no default here
    application:set_env(ese, model_budget, #{host => #{per_sim_minute => 6, concurrent => 2, queue => 10},
                                             cluster => #{concurrent => 1}}),
    try
        #{per_sim_minute := 6, concurrent := 2, queue := 10} = ese_model:budget(host),
        #{per_sim_minute := 60, concurrent := 1, queue := 200} = ese_model:budget(cluster)
    after
        application:unset_env(ese, model_budget)
    end.

%% A goal's time per level: the top's times the level's factor, the domain's to set.
the_domains_goal_timeouts() ->
    application:set_env(ese, goal_timeout_ms, 1000),
    try
        700 = ese_mgr:goal_timeout(cluster),
        1000 = ese_mgr:goal_timeout(host),
        application:set_env(ese, goal_timeout_factors, #{cluster => 0.5, host => 0.8}),
        500 = ese_mgr:goal_timeout(cluster),
        800 = ese_mgr:goal_timeout(host)
    after
        application:unset_env(ese, goal_timeout_ms), application:unset_env(ese, goal_timeout_factors)
    end.

model_call(#{prompt := P, level := cluster}) -> {<<"test model: ", P/binary>>, <<"test-model-1">>}.

wait(_, 0) -> error(timeout);
wait(F, N) -> case F() of true -> ok; false -> receive after 20 -> wait(F, N - 1) end end.

%% With a durable store and restore_on_start, a node started again brings back
%% every entity the store holds, at its last committed version.
restore_on_start_test() ->
    Dir = filename:join("/tmp", "ese-restore-" ++ integer_to_list(erlang:unique_integer([positive]))),
    application:set_env(ese, store_dir, Dir),
    application:set_env(ese, restore_on_start, true),
    try
        Sup1 = setup(),
        Ids = [<<"s1">>, <<"s2">>, <<"s3">>],
        _ = [start(Id, #{x => 1.0}) || Id <- Ids],
        {accepted, _} = cmd(ese:whereis(<<"s2">>), <<"k">>, push, #{dv => 0.25}),
        #{state_version := V2} = status(ese:whereis(<<"s2">>)),
        cleanup(Sup1),
        Sup2 = setup(),
        Back = wait_for(fun() -> [ese:whereis(Id) || Id <- Ids] end, 50),
        ?assert(lists:all(fun is_pid/1, Back)),
        #{v := 0.25, pushes := 1, state_version := V2} = status(ese:whereis(<<"s2">>)),
        cleanup(Sup2)
    after
        application:unset_env(ese, store_dir),
        application:unset_env(ese, restore_on_start),
        os:cmd("rm -rf " ++ Dir)
    end.

wait_for(F, 0) -> F();
wait_for(F, N) ->
    R = F(),
    case lists:all(fun is_pid/1, R) of
        true -> R;
        false -> timer:sleep(20), wait_for(F, N - 1)
    end.


%% The store as a write-ahead log (store_backend wal): a node started again brings back
%% every entity at its last committed version, its commands' outcomes with it; and the
%% same after the log was compacted many times over (wal_compact_records small).
wal_store_test_() ->
    {timeout, 60, [fun() -> wal_restart(200_000) end, fun() -> wal_restart(5) end]}.

wal_restart(Compact) ->
    Dir = filename:join("/tmp", "ese-wal-" ++ integer_to_list(erlang:unique_integer([positive]))),
    [application:set_env(ese, K, V) || {K, V} <- [{store_dir, Dir}, {restore_on_start, true},
                                                   {store_backend, wal}, {wal_compact_records, Compact}]],
    try
        Sup1 = setup(),
        Ids = [<<"w", (integer_to_binary(I))/binary>> || I <- lists:seq(1, 8)],
        _ = [start(Id, #{x => 1.0}) || Id <- Ids],
        [{accepted, _} = cmd(ese:whereis(<<"w2">>), <<"k", (integer_to_binary(I))/binary>>, push, #{dv => 0.25})
         || I <- lists:seq(1, 6)],
        #{state_version := V2, pushes := 6} = status(ese:whereis(<<"w2">>)),
        true = filelib:is_file(filename:join(Dir, "partition-" ++ integer_to_list(ese:partition(<<"w2">>)) ++ ".wal")),
        cleanup(Sup1),
        Sup2 = setup(),
        Back = wait_for(fun() -> [ese:whereis(Id) || Id <- Ids] end, 50),
        ?assert(lists:all(fun is_pid/1, Back)),
        #{pushes := 6, state_version := V2} = status(ese:whereis(<<"w2">>)),
        %% a command's outcome came back with it: the same key again, its first outcome
        {duplicate, _} = cmd(ese:whereis(<<"w2">>), <<"k3">>, push, #{dv => 0.25}),
        cleanup(Sup2)
    after
        [application:unset_env(ese, K) || K <- [store_dir, restore_on_start, store_backend, wal_compact_records]],
        os:cmd("rm -rf " ++ Dir)
    end.
