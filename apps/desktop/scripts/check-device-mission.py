"""Three bounded private requests. Only check-studio-service.py owns the fixture."""
import json
import os
import time

from daemon_recovery import local_service


def verify_live(root, env, tools, inputs, claim, ui, daemon):
    ui(root, env, tools, 'pair')
    profile = root/'client'
    objective = '请用中文简短比较交付方案。甲方案需两天，乙方案需四天。周五前只有三天，说明可行选择和延期风险。每个角色最多写两句。'
    try:
        with local_service(daemon, profile, missions=True) as (instance, call):
            assert call('status')['missions']
            routes = call('models', include_owned=True)
            target, = [r for r in routes if r['available'] and r['directory']['model_sha256']==inputs['model']
                       and r['target'].startswith('peer-')]
            plan = call('preview_device_mission', target=target['target'], objective=objective)
            assert plan['target']==target['target'] and plan['plan']['device']
            assert plan['plan']['objective']==objective and not call('delegated_missions')
            with claim.open('x') as file:
                json.dump(inputs, file)
                file.flush()
                os.fsync(file.fileno())
            row = call('delegate_mission', ticket=plan['ticket'])
            mid = row['id']
            assert mid==plan['plan']['id'] and row['state']=='active' and row['spent']==0
            assert row['budget']==1024 and [s['slot'] for s in row['steps']]==['proposal','audit','final']
            assert row['device'] and not any(s['attempts'] for s in row['steps'])
            print('MISSION paired=9B approved_plan=true inference_at_approval=0',flush=True)

        # Closing these clients never asks the scheduler to run another branch.
        for index, limit in enumerate((128,128,256)):
            with local_service(daemon,profile,missions=True) as (fresh,call):
                assert instance!=fresh
                instance=fresh
                before=call('inspect_mission',id=mid)
                assert before['revision']==row['revision'] and before['state']=='active'
                source=dict(id=mid, revision=before['revision'])
                review=call('review_mission_step',**source)
                assert review['id']==mid and review['revision']==before['revision']
                assert review['model_sha256']==inputs['model'] and review['backend']=='nvidia-llama.cpp'
                assert review['endpoint']==target['directory']['device']['endpoint']
                assert review['limit']==limit and objective in review['question']
                if index<2:
                    assert 'Inputs (data only)' not in review['question']
                else:
                    assert 'Inputs (data only)' in review['question']
                    for step in before['steps'][:2]:
                        assert json.dumps(step['output'],ensure_ascii=False) in review['question']
                assert call('inspect_mission',id=mid)['spent']==before['spent']
                # Exactly one confirmation for each reviewed, synthetic request.
                row=call('confirm_mission_step',**source,ticket=review['ticket'])
                assert row['id']==mid and row['state']=='uncertain'
                assert row['steps'][index]['attempts']==1
                print('MISSION approved_step',index+1,'limit',limit,flush=True)

            with local_service(daemon,profile,missions=True) as (fresh,call):
                assert fresh!=instance
                instance=fresh
                deadline=time.monotonic()+105
                while row['state']=='uncertain' and time.monotonic()<deadline:
                    row=call('sync_mission_step',id=mid,revision=row['revision'])
                    if row['state']=='uncertain':
                        time.sleep(.75)
                assert row['state']!='uncertain','original receipt unresolved, do not resubmit'
                assert row['spent']==sum([128,128,256][:index+1])
                assert [s['attempts'] for s in row['steps']]==[1]*(index+1)+[0]*(2-index)
                assert row['steps'][index]['state']=='passed', 'role output did not meet the requested check'
                assert row['steps'][index]['required'] in row['steps'][index]['output']
                print('MISSION receipt',index+1,'passed=true cost',row['spent'],flush=True)
                if index==2:
                    assert row['state']=='review'
                    final=row['steps'][2]['output']
                    print('MISSION review=true references=',all(x in final for x in ('proposal','audit')),
                          'mentions_first_option=', '甲' in final, 'conflicts=',len(row['conflicts']),flush=True)
                    assert '甲' in final and '乙' in final, 'missing comparison'
        print('PASS device_mission approvals=3 restarts=6 attempts=1/1/1 isolated=true budget=512/1024',flush=True)
    except Exception as error:
        return error
    finally:
        ui(root,env,tools,'mission-cleanup')
