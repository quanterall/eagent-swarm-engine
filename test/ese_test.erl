%% ese_test.erl
%% eSE on its own, with the test entity (ese_test_entity, ese_test_rules):
%% owners, commands, the Safety Validator, safe hold, the clock, recovery,
%% managers and procedures.
-module(ese_test).
-include_lib("eunit/include/eunit.hrl").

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
      fun deferred_until_fresh_telemetry/0]}.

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
    [application:unset_env(ese, K) || K <- [entity, safety_rules, partitions, metrics, safety_policy]],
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

wait(_, 0) -> error(timeout);
wait(F, N) -> case F() of true -> ok; false -> receive after 20 -> wait(F, N - 1) end end.
