# Changelog

## 0.2.0

- **Full eagent owners for any entity:** the generic part of satellite-swarm-eagents' eagent owner moves into eSE.
  - `ese_agent`: a new optional behaviour for the domain's part (profile, readings, device API commands).
  - `ese_eagent`: registers owner and group agents and records readings after every step.
  - `ese_device_api`: the device API's logic, which the domain serves over HTTP.
- **Settings:** `agent`, `eagent_owners`, `eagent_device_api`, `eagent_owner_name`, `eagent_analyze` (app env `ese`).
- **Tests:** 13, three of them for eagent owners, with stand-ins for eagent's API.

## 0.1.0

- **Origin:** eSE, separated from [satellite-swarm-eagents](https://github.com/quanterall/satellite-swarm-eagents)
  0.7.0. There it ran up to 1,000,000 light owners of simulated satellites on one node.
- **What moves out:**
  - the owner (`ese_owner`) and its domain behaviour (`ese_entity`);
  - the Safety Validator (`ese_safety`, `ese_safety_shard`) and its domain behaviour (`ese_rules`);
  - the clock and steppers;
  - the managers and their supervisors;
  - partitions, keepers and the store;
  - procedures, the model budget, events and metrics.
- **Configuration:** a domain sets `entity` and `safety_rules`; without them eSE refuses instead of assuming
  satellites.
- **Tests:** eSE's own, on a test entity (a point on a line with fuel).
