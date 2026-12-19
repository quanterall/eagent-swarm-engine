%% ese_test_entity.erl
%% The smallest entity that uses all of eSE, for its tests: a point on a line
%% with fuel. Its one actuation is a push (a change of velocity, costing fuel
%% in proportion); it moves at its velocity between steps; low fuel is an
%% alert, negative fuel or a non-finite position is not valid. Its procedure,
%% "hold-position", pushes it back towards the goal's position. As an
%% ese_agent it gives its eagent owner a profile, readings and a "push" command.
-module(ese_test_entity).
-behaviour(ese_entity).
-behaviour(ese_agent).

-export([init/1, telemetry/2, fault/2, limits/1, severity/1, valid/1, actions/0, validator_state/1,
         start_action/5, hold/1, advance/3, step_actions/2, report/2, summary/1, physics_state/1,
         limit_defaults/0, aggregate0/0, aggregate_merge/2, cluster_goal/2, procedures/0, plural/0,
         action_rejected/4]).
-export([profile/1, readings/2, api_command/3]).
-export([incident_prompt/2, incident_rules/1]).

-define(S, 1.0e9).

init(Spec) ->
    {ok, #{x => maps:get(x, Spec, 0.0), v => maps:get(v, Spec, 0.0), fuel => maps:get(fuel, Spec, 10.0),
           temp => maps:get(temp, Spec, 20.0), pushes => 0, broken => false}}.

telemetry(Sample, D) -> D#{temp := maps:get(temp, Sample, maps:get(temp, D))}.

fault(break, D) -> D#{broken := true};
fault(invalid, D) -> D#{x := nan};
fault(clear, D) -> D#{broken := false}.

limits(#{fuel := F, broken := B}) ->
    [K || {K, true} <- [{fuel_low, F < maps:get(fuel_min, ese_limits:get())}, {broken, B}]].

severity(broken) -> critical;
severity(_) -> warning.

valid(#{x := X, fuel := F}) -> is_float(X) andalso F >= 0.0.

actions() -> [push].

validator_state(D) -> maps:with([x, v, fuel, broken], D).

start_action(#{decision := approved}, push, #{dv := Dv}, _Ctx, #{v := V, fuel := F, pushes := N} = D) ->
    D#{v := V + Dv, fuel := F - abs(Dv), pushes := N + 1}.

hold(#{} = D) -> D#{v := 0.0}.

advance(#{sim_ns := From}, To, #{x := X, v := V} = D) when is_float(X) ->
    {ok, D#{x := X + V * (To - From) / ?S}};
advance(_, _, _) -> {failed, invalid_position}.

step_actions(#{objective := #{goal_type := hold_position, x := Goal}, lifecycle := active, id := Id, version := Ver},
             #{x := X, v := V}) when abs(X - Goal) > 1.0, V == 0.0 ->
    Dv = case X < Goal of true -> 0.5; false -> -0.5 end,
    Key = iolist_to_binary(["hp/", Id, "/", integer_to_binary(Ver)]),
    [#{procedure => <<"hold-position">>, version => 1, key => Key, type => push, payload => #{dv => Dv},
       event => {procedure_push, #{dv => Dv}}}];
step_actions(_, _) -> [].

report(_Ctx, #{fuel := F}) -> #{fuel_sum => F}.

summary(D) -> maps:with([x, v, fuel, pushes, rejected], D).

%% a push its procedure proposed and the validator refused: remembered, with why
action_rejected(_Ctx, #{type := Type}, Reasons, D) -> D#{rejected => {Type, Reasons}}.

physics_state(D) -> maps:with([x, v, fuel], D).

limit_defaults() -> #{fuel_min => 1.0}.

aggregate0() -> #{fuel_sum => 0.0}.

aggregate_merge(A, B) -> #{fuel_sum => maps:get(fuel_sum, A, 0.0) + maps:get(fuel_sum, B, 0.0)}.

cluster_goal(Goal, _Latest) -> Goal.

procedures() ->
    [#{id => <<"hold-position">>, version => 1, purpose => <<"stay near the goal's position">>,
       params => #{}, evidence => #{min_shadow_decisions => 1, min_executions => 1, max_failure_rate => 1.0,
                                    max_safety_violations => 0},
       status => active, approvals => [#{by => <<"installation">>, scripted => true, for => active}], previous => none}].

plural() -> "points".

%% The incident's words, the domain's own (optional callbacks)
incident_prompt(Mgr, #{n := N, degraded := D}) ->
    iolist_to_binary(io_lib:format("incident in ~s, ~p of ~p points with alerts", [Mgr, D, N])).
incident_rules(#{n := N, degraded := D}) ->
    iolist_to_binary(io_lib:format("rules: ~p degraded of ~p", [D, N])).

%% -- ese_agent --------------------------------------------------------------------

profile(#{id := Id}) ->
    #{owner_of => [<<"test point ">>, Id], name => <<"Point ", Id/binary>>, description => <<"A point on a line.">>,
      metrics => [#{<<"name">> => <<"fuel">>, <<"unit">> => <<"kg">>, <<"description">> => <<"fuel left">>,
                    <<"min">> => maps:get(fuel_min, ese_limits:get())}],
      manual => <<"\n\nPOST /commands {\"type\": \"push\", \"dv\": n}.">>,
      depends_on => [<<"line">>],
      %% a domain's own monitor settings, for one point (ese_test: over eSE's defaults)
      monitor => case Id of <<"watched">> -> #{<<"window_minutes">> => 5, <<"judge">> => <<"window">>}; _ -> #{} end}.

readings(_Ctx, #{x := X, fuel := F}) -> #{<<"x">> => X, <<"fuel">> => F}.

api_command(_Id, #{<<"type">> := <<"push">>, <<"dv">> := Dv}, _Status) when is_number(Dv) ->
    {command, push, #{dv => float(Dv)}};
api_command(_Id, #{<<"type">> := <<"ping">>}, _Status) -> {reply, 200, #{pong => true}};
api_command(_, _, _) -> {error, <<"type must be safe_hold, resume, push with dv, or ping">>}.
