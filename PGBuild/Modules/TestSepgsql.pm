
# Package Namespace is hardcoded. Modules must live in
# PGBuild::Modules

=comment

Copyright (c) 2003-2024, Andrew Dunstan

See accompanying License file for license details

=cut

package PGBuild::Modules::TestSepgsql;

use PGBuild::Log;
use PGBuild::Options;
use PGBuild::SCM;
use PGBuild::Utils qw(:DEFAULT $steps_completed $tmpdir);

use File::Copy;
use File::Find;
use File::Temp qw(tempdir);

use Cwd qw(cwd abs_path);

use strict;
use warnings;

our ($VERSION); $VERSION = 'REL_22';

my $hooks = {
	'build' => \&build,
	'install' => \&install,
	'locale-end' => \&locale_end,
	'cleanup' => \&cleanup,
};

sub setup
{
	my $class = __PACKAGE__;

	my $buildroot = shift;    # where we're building
	my $branch = shift;       # The branch of Postgres that's being built.
	my $conf = shift;         # ref to the whole config object
	my $pgsql = shift;        # postgres build dir

	my $enforcing = `getenforce 2>&1`;
	chomp $enforcing;
	die "SELinux is not enforcing"
	  unless $enforcing eq 'Enforcing';

	my $self = {
		buildroot => $buildroot,
		pgbranch => $branch,
		bfconf => $conf,
		pgsql => $pgsql,
		srcdir => $from_source || "$buildroot/$branch/pgsql",

		# If the policy module is already loaded (e.g. installed permanently)
		# we use it as is, and neither install nor remove it.
		preinstalled =>
		  -e "/sys/fs/selinux/booleans/sepgsql_regression_test_mode",
	};
	bless($self, $class);

	# for each instance you create, do:
	register_module_hooks($self, $hooks);
	return;
}

# assumes the user has passwordless sudo privs
# location of selinux Makefile is also hardcoded,
# although it's fairly likely to be stable.

sub build
{
	my $self = shift;
	my $srcdir = $self->{srcdir};

	# From release 18 on, sepgsql is tested by a TAP test, run along with
	# the other contrib TAP tests when PG_TEST_EXTRA includes sepgsql. That
	# test still needs the policy module, which we build and install here
	# unless it's already loaded.
	# For earlier releases we run the regression tests ourselves at locale-end.
	# We can only tell which case applies once the source is checked out.
	$self->{tap} = -d "$srcdir/contrib/sepgsql/t";
	$self->add_test_extra() if $self->{tap};

	return if $self->{preinstalled};

	print time_str(), "building sepgsql policy module\n" if $verbose;

	# the main build will set up sepgsql, what we need to do here is build
	# the policy module. Do it in a scratch directory so we don't pollute
	# the source tree, and so it works for vpath and meson builds.

	my $policydir = tempdir("sepgsql-policy.XXXXXX", TMPDIR => 1, CLEANUP => 1);
	$self->{policydir} = $policydir;
	copy("$srcdir/contrib/sepgsql/sepgsql-regtest.te", $policydir)
	  || die "copying sepgsql-regtest.te: $!";

	my $make = $self->{bfconf}->{make};
	my @log =
	  run_log("cd $policydir && $make -f /usr/share/selinux/devel/Makefile");
	my $status = $? >> 8;

	writelog("sepgsql-policy-build", \@log);
	print "======== build sepgsql policy log ========\n", @log
	  if ($verbose > 1);
	send_result("sepgsql-policy-build", $status, \@log)
	  if $status;
	$steps_completed .= " sepgsql-policy-build";

	return;
}

# make sure PG_TEST_EXTRA includes sepgsql so the TAP test runs
sub add_test_extra
{
	my $self = shift;
	my $extra = $ENV{PG_TEST_EXTRA};

	# For both meson and configure, a PG_TEST_EXTRA in the environment
	# overrides the value given at setup time, so if there's nothing in the
	# environment, start with the setup time value. By now the main script
	# has removed whichever of meson_opts/config_opts isn't being used.
	if (!defined $extra)
	{
		my $bfconf = $self->{bfconf};
		my @opts;
		push @opts,
		  map { /^-DPG_TEST_EXTRA=(.*)/ ? $1 : () } @{ $bfconf->{meson_opts} }
		  if ref $bfconf->{meson_opts} eq 'ARRAY';
		push @opts,
		  map { /^PG_TEST_EXTRA=(.*)/ ? $1 : () } @{ $bfconf->{config_opts} }
		  if ref $bfconf->{config_opts} eq 'ARRAY';

		# as with meson and configure, the last setting wins
		($extra = $opts[-1]) =~ s/^(["'])(.*)\1$/$2/ if @opts;
	}
	$extra //= "";
	return if $extra =~ /\bsepgsql\b/;
	$extra = $extra ? "$extra sepgsql" : "sepgsql";
	$ENV{PG_TEST_EXTRA} = $extra;

	# Record the setting in build_env too. The reported config is a dump of
	# the config hash, so otherwise it would show only the owner's setting
	# (if any), and not the value the tests actually ran with.
	$self->{bfconf}->{build_env}->{PG_TEST_EXTRA} = $extra;
	return;
}

sub install
{
	my $self = shift;
	my $policydir = $self->{policydir};
	my @log;
	my $status = 0;

	unless ($self->{preinstalled})
	{
		print time_str(), "installing sepgsql policy module\n"
		  if $verbose;

		@log = run_log("cd $policydir && sudo semodule -u sepgsql-regtest.pp");
		$status = $? >> 8;

		$self->{module_installed} = $status == 0;
	}

	if ($status == 0
		&& `getsebool sepgsql_regression_test_mode 2>&1` !~ /-->\s*on/)
	{
		push(@log, run_log("sudo setsebool sepgsql_regression_test_mode on"));
		$status = $? >> 8;
	}

	return unless @log;

	writelog("sepgsql-policy-install", \@log);
	print "======== install sepgsql policy log ========\n", @log
	  if ($verbose > 1);
	send_result("sepgsql-policy-install", $status, \@log)
	  if $status;
	$steps_completed .= " sepgsql-policy-install";

	return;
}

sub locale_end
{
	my $self = shift;
	my $locale = shift;
	my $pgsql = $self->{pgsql};
	my $srcdir = abs_path("$self->{srcdir}/contrib/sepgsql");

	# the TAP test does the work for newer branches
	return if $self->{tap};

	return unless $locale eq 'C';

	print time_str(), "testing sepgsql\n"
	  if $verbose;

	# set up a different data directory for selinux
	my @log = run_log(
		"cd inst && bin/initdb -A trust -U buildfarm --no-locale sepgsql");

	my $status = $? >> 8;

	open(my $handle, ">>", "inst/sepgsql/postgresql.conf")
	  || die "opening inst/sepgsql/postgresql.conf: $!";
	my $param = "unix_socket_directories";
	print $handle "\n# Configuration added by buildfarm client\n\n";
	print $handle "$param = '$tmpdir'\n";
	print $handle "listen_addresses = ''\n";
	print $handle "shared_preload_libraries = 'sepgsql'\n";
	close $handle;

	my $sepgsql;
	my $wanted = sub {
		/^sepgsql\.sql\z/s && ($sepgsql = $File::Find::name);
	};
	File::Find::find($wanted, "inst/share");

	die "No sepgsql.sql found" unless $sepgsql;

	local %ENV = %ENV;
	$ENV{PGDATA} = cwd() . "/inst/sepgsql";
	$ENV{PATH} = cwd() . "/inst/bin:$ENV{PATH}";
	$ENV{PGHOST} = $tmpdir;

	foreach my $db (qw(template0 template1 postgres))
	{
		last if $status;
		my $cmd = "inst/bin/postgres --single -F -c exit_on_error=true $db";

		# no run_log due to redirections
		my @nlog = `$cmd < $sepgsql 2>&1 1>/dev/null`;
		push(@log,
			"====== installing sepgsql in single user mode in $db =========\n",
			@nlog);
		$status = $? >> 8;
	}

	if ($status)
	{
		writelog("sepgsql-test", \@log);
		print "======== test sepgsql setup ========\n", @log
		  if ($verbose > 1);
		send_result("test-sepgsql", $status, \@log);
	}

	my @startlog =
	  run_log("cd inst && bin/pg_ctl -D sepgsql -l sepgsql.log -w start");
	push(@log, "============ sepgsql start log\n", @startlog);
	$status = $? >> 8;

	if ($status)
	{
		writelog("sepgsql-test", \@log);
		print "======== test sepgsql ========\n", @log
		  if ($verbose > 1);
		send_result("test-sepgsql", $status, \@log);
	}

	# Run pg_regress directly, rather than using the test_sepgsql script,
	# which relies on "make installcheck" and so doesn't work for meson or
	# vpath builds.
	my @tests = qw(label dml ddl alter misc);
	push @tests, 'truncate'
	  if -f '/sys/fs/selinux/class/db_table/perms/truncate';
	my $inst = abs_path("inst");
	my @testlog =
	  run_log("$pgsql/src/test/regress/pg_regress --inputdir=$srcdir "
		  . "--outputdir=$pgsql/contrib/sepgsql --bindir=$inst/bin "
		  . "--launcher=$srcdir/launcher --dbname=contrib_regression @tests");
	push(@log, "============= sepgsql tests ============\n", @testlog);
	$status = $? >> 8;

	my $log = PGBuild::Log->new("sepgsql-test");
	$log->add_log("$pgsql/contrib/sepgsql/regression.diffs");
	$log->add_log("inst/sepgsql.log") if $status;


	my @stoplog = run_log("cd inst && bin/pg_ctl -D sepgsql stop");
	$log->add_log_lines("sepgsql-stop-log", \@stoplog);
	push(@log, $log->log_string);

	$status ||= $? >> 8;
	writelog("sepgsql-test", \@log);

	if ($status)
	{
		print "======== test sepgsql ========\n", @log
		  if ($verbose > 1);
		send_result("test-sepgsql", $status, \@log);
	}

	$steps_completed .= " sepgsql-test";

	return;
}

sub cleanup
{
	my $self = shift;

	return unless $self->{module_installed};

	print time_str(), "cleaning up ", __PACKAGE__, "\n" if $verbose > 1;

	system("sudo semodule -r sepgsql-regtest >/dev/null ");
	return;
}

1;
