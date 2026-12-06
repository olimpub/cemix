import os
import shutil
import re
import time
from watchdog.events import FileSystemEventHandler
from database import DatabaseOperations
from datetime import datetime

class FileHandler(FileSystemEventHandler):
    def __init__(self, source_dir, success_dir, failed_dir, no_plate_dir, processed_files=None, dir_name=None):
        self.source_dir = source_dir
        self.success_dir = success_dir
        self.failed_dir = failed_dir
        self.no_plate_dir = no_plate_dir
        self.dir_name = dir_name
        self.processed_files = processed_files if processed_files is not None else set()
        self.last_processed_time = {}

        self.entry_type_mapping = {
            "teher_be": 1,
            "porta_be": 3
        }

    def safe_move(self, src, dst, attempts=5, delay=2):
        for attempt in range(attempts):
            try:
                shutil.move(src, dst)
                print(f"Fájl sikeresen áthelyezve: {src} -> {dst}")
                return True
            except PermissionError as e:
                print(f"PermissionError: {e}. Próbálkozás újra {attempt + 1}/{attempts} alkalommal...")
                time.sleep(delay)
        print(f"Sikertelen áthelyezés ennyi próbálkozás után: {src}")
        return False

    def on_created(self, event):
        if event.is_directory:
            return
        
        time.sleep(3)

        filepath = event.src_path
        filename = os.path.basename(filepath)

        _, file_extension = os.path.splitext(filename)
        if file_extension.lower() != '.jpg':
            print(f"Nem JPG fájl, figyelmen kívül hagyva: {filename}")
            return

        if filename in self.processed_files:
            print(f"A fájl már feldolgozásra került: {filename}")
            return

        current_time = time.time()
        if filename in self.last_processed_time:
            elapsed_time = current_time - self.last_processed_time[filename]
            if elapsed_time < 10:
                print(f"A fájl már feldolgozásra került az elmúlt 10 másodpercben: {filename}")
                return

        match = re.search(r'(?:porta_ki_|teher_be_|porta_be_)([A-Z0-9]+)', filename)

        actual_time = datetime.now().strftime("%Y-%m-%d %H:%M:%S")

        try:
            if match:
                plate_number = match.group(1)
                print(f"A rendszám felismerve: {plate_number}")
                print(f"[{actual_time}]")

                if len(plate_number) >= 6:
                    location_code, entry_type = self.dir_name.split('-')
                    success_flag = 1

                    self.processed_files.add(filename)

                    DatabaseOperations().Databasevalidate(plate_number, location_code, entry_type, success_flag)
                    print(f"Rendszám: {plate_number}, Gyár: {location_code}, Sorompó: {entry_type}, Státusz: {success_flag}")
                    
                    if self.safe_move(filepath, os.path.join(self.success_dir, filename)):
                        print(f"A fájl áthelyezve a SUCCESS mappába: {filename}")
                else:
                    location_code, entry_type = self.dir_name.split('-')
                    success_flag = 0

                    self.processed_files.add(filename)

                    DatabaseOperations().Databasevalidate(plate_number, location_code, entry_type, success_flag)
                    if self.safe_move(filepath, os.path.join(self.failed_dir, filename)):
                        print(f"A fájl áthelyezve a FAILED mappába: {filename}")
            else:
                location_code, entry_type = self.dir_name.split('-')
                success_flag = 0
                plate_number = "NA"
                print("A rendszámot nem sikerült felismerni.")
                print(f"[{actual_time}]")

                self.processed_files.add(filename)

                DatabaseOperations().Databasevalidate(plate_number, location_code, entry_type, success_flag)
                if self.safe_move(filepath, os.path.join(self.no_plate_dir, filename)):
                    print(f"A fájl áthelyezve a NO_PLATE mappába: {filename}")

            self.last_processed_time[filename] = current_time

        except FileNotFoundError:
            print(f"Fájl nem található vagy már áthelyezte: {filename}")
