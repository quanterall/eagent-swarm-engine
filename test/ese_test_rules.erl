%% ese_test_rules.erl
%% The test entity's actuation rules: a push of at most max_dv, leaving fuel.
-module(ese_test_rules).
-behaviour(ese_rules).

-export([default_policy/0, schema/2, checks/4, violations/0]).

default_policy() -> #{version => <<"test-policy-1">>, max_dv => 2.0}.

schema(#{type := push, payload := #{dv := Dv}, deadline_sim_ns := Dl}, _P) when is_number(Dv), is_integer(Dl) ->
    {ok, Dv};
schema(_, _) -> {error, [malformed]}.

checks(_Req, St, Dv, P) ->
    {[R || {R, true} <- [{dv_too_large, abs(Dv) > maps:get(max_dv, P)},
                         {no_fuel, maps:get(fuel, St) - abs(Dv) < 0.0},
                         {broken, maps:get(broken, St, false)}]],
     #{dv => Dv}}.

violations() -> [dv_too_large, malformed].
