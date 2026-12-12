CLUSTER_NAME ?= etcd-lab
export CLUSTER_NAME

.PHONY: bootstrap inspect objects defrag defrag-schedule snapshot quota-warning quota-alarm kine restore teardown all

bootstrap:
	./experiments/00-bootstrap.sh

inspect:
	./experiments/01-inspect.sh

objects:
	./experiments/02-object-size.sh

defrag:
	./experiments/03-defrag.sh

# Installs a CronJob. Not part of `all`: it does not prove the gap, and it stays until teardown.
defrag-schedule:
	./experiments/09-defrag-schedule.sh

snapshot:
	./experiments/06-snapshot.sh

quota-warning:
	./experiments/05-quota-warning.sh

quota-alarm:
	./experiments/04-quota-alarm.sh

kine:
	./experiments/08-kine.sh

restore:
	CONFIRM=restore ./experiments/07-restore.sh

teardown:
	./experiments/99-teardown.sh

# Safe order: alarm and warning restart etcd, so they run after the read-only checks.
all: bootstrap inspect objects defrag snapshot quota-warning quota-alarm kine
